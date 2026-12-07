//! Hybrid Immediate/Retained Widget & Layout System for Zig + Skia.
//! Supports two-phase execution:
//!   1. `Pass.input` (CPU-only layout, hit-testing, scroll wheel / scrollbar handling, and dirty-rect calculation)
//!   2. `Pass.paint` (Hardware scissor-clipped Skia rendering with cached `SkTextBlob`s)

const std = @import("std");
const builtin = @import("builtin");
const app_options = @import("app_options");
const enable_skia = app_options.enable_skia;
const graphics = @import("graphics");
const skia = @import("skia");
const platform = @import("platform");
const c = skia.c;
const Color = graphics.Color;
pub const Rect = graphics.Rect;
const Canvas = skia.Canvas;
const Paint = skia.Paint;
const Font = skia.Font;
const PlatformContext = platform.PlatformContext;

pub const painter_skia_mod = @import("painter_skia.zig");
pub const theme_mod = @import("theme.zig");
pub const declarative_mod = @import("declarative.zig");
pub const layout_mod = @import("layout.zig");
pub const damage_mod = @import("damage.zig");
pub const icons_mod = @import("icons.zig");
pub const text_input_mod = @import("text_input.zig");
pub const text_editor_mod = @import("text_editor.zig");
pub const text_cache_mod = @import("text_cache.zig");
pub const markdown_mod = @import("markdown.zig");
pub const mermaid_mod = @import("mermaid.zig");
pub const code_editor_mod = @import("code_editor.zig");
pub const vterm_mod = @import("vterm.zig");
pub const native_zsh_mod = @import("shell_runtime.zig");
pub const pdf_viewer_mod = @import("pdf_viewer.zig");
pub const image_viewer_mod = @import("image_viewer.zig");
pub const audio_player_mod = @import("audio_player.zig");
pub const video_player_mod = @import("video_player.zig");
pub const app_runner_mod = @import("app_runner.zig");
pub const dock_mod = @import("dock.zig");
pub const frame_cache_mod = @import("frame_cache.zig");
pub const virtual_list_mod = @import("virtual_list.zig");
pub const cards_mod = @import("cards.zig");
pub const stage_mod = @import("stage.zig");
pub const inspector_mod = @import("inspector.zig");
pub const command_registry_mod = @import("command_registry.zig");
pub const data_grid_mod = @import("data_grid.zig");
pub const charts_mod = @import("charts.zig");
pub const node_graph_mod = @import("node_graph.zig");
pub const tree_view_mod = @import("tree_view.zig");
pub const app_simulator_mod = @import("app_simulator.zig");
pub const reconciler_mod = @import("reconciler.zig");

pub const Theme = theme_mod.Theme;
pub const ThemePreset = theme_mod.ThemePreset;
pub const SyntaxPalette = theme_mod.SyntaxPalette;
pub const View = declarative_mod.View;
pub const CommandQueue = declarative_mod.CommandQueue;
pub const isSafeCapture = declarative_mod.isSafeCapture;
pub const FlexSize = declarative_mod.FlexSize;
pub const ElideMode = declarative_mod.ElideMode;
pub const SyntaxLanguage = graphics.SyntaxLanguage;
pub const Pass = layout_mod.Pass;
pub const Direction = layout_mod.Direction;
pub const Size = layout_mod.Size;
pub const Padding = layout_mod.Padding;
pub const BorderEdges = layout_mod.BorderEdges;
pub const BoxStyle = layout_mod.BoxStyle;
pub const ContainerPreset = layout_mod.ContainerPreset;
pub const ContainerConfig = layout_mod.ContainerConfig;
pub const ScrollDelta = layout_mod.ScrollDelta;
pub const snapScrollAxis = layout_mod.snapScrollAxis;
pub const ScrollState = layout_mod.ScrollState;
pub const LayoutContainer = layout_mod.LayoutContainer;
pub const MaxDamageRects = damage_mod.MaxDamageRects;
pub const DamageList = damage_mod.DamageList;
pub const Icon = icons_mod.Icon;
pub const IconButtonOptions = icons_mod.IconButtonOptions;
pub const TextInputState = text_input_mod.TextInputState;
pub const TextFieldOptions = text_input_mod.TextFieldOptions;
pub const TextFieldResult = text_input_mod.TextFieldResult;
pub const TextAreaOptions = text_input_mod.TextAreaOptions;
pub const TextAreaResult = text_input_mod.TextAreaResult;
pub const TextEditorBuffer = text_editor_mod.TextEditorBuffer;
pub const TextEditorState = text_editor_mod.TextEditorState;
pub const TextEditorOptions = text_editor_mod.TextEditorOptions;
pub const TextEditorResult = text_editor_mod.TextEditorResult;
pub const stepListSelection = text_input_mod.stepListSelection;
pub const TextCache = text_cache_mod.TextCache;
pub const TextCacheStats = text_cache_mod.TextCacheStats;
pub const MarkdownOptions = markdown_mod.MarkdownOptions;
pub const MarkdownBubbleOptions = markdown_mod.MarkdownBubbleOptions;
pub const MarkdownResult = markdown_mod.MarkdownResult;
pub const MarkdownViewState = markdown_mod.MarkdownViewState;
pub const MarkdownViewerOptions = markdown_mod.MarkdownViewerOptions;
pub const MarkdownViewerResult = markdown_mod.MarkdownViewerResult;
pub const CodeLanguage = code_editor_mod.CodeLanguage;
pub const BracketMatch = code_editor_mod.BracketMatch;
pub const CompletionPopupItem = code_editor_mod.CompletionPopupItem;
pub const CodeEditorOptions = code_editor_mod.CodeEditorOptions;
pub const VirtualTextAnnotation = code_editor_mod.VirtualTextAnnotation;
pub const DebugVarAnnotation = code_editor_mod.DebugVarAnnotation;
pub const CodeEditorResult = code_editor_mod.CodeEditorResult;
pub const CodeEditorBuffer = code_editor_mod.CodeEditorBuffer;
pub const CodeEditorState = code_editor_mod.CodeEditorState;
pub const findMatchingBracket = code_editor_mod.findMatchingBracket;
pub const drawSyntaxHighlightedLine = code_editor_mod.drawSyntaxHighlightedLine;
pub const VTerm = vterm_mod.VTerm;
pub const native_zsh = native_zsh_mod;
pub const PdfOutlineItem = pdf_viewer_mod.PdfOutlineItem;
pub const PdfTextPos = pdf_viewer_mod.PdfTextPos;
pub const PdfPageInfo = pdf_viewer_mod.PdfPageInfo;
pub const PdfDocumentData = pdf_viewer_mod.PdfDocumentData;
pub const PdfViewState = pdf_viewer_mod.PdfViewState;
pub const PdfViewerOptions = pdf_viewer_mod.PdfViewerOptions;
pub const PdfViewerResult = pdf_viewer_mod.PdfViewerResult;
pub const parsePdfDocument = pdf_viewer_mod.parsePdfDocument;
pub const SAMPLE_PDF_DOC = pdf_viewer_mod.SAMPLE_PDF_DOC;
pub const ImageBackdrop = image_viewer_mod.ImageBackdrop;
pub const ImageViewState = image_viewer_mod.ImageViewState;
pub const ImageViewerOptions = image_viewer_mod.ImageViewerOptions;
pub const ImageViewerResult = image_viewer_mod.ImageViewerResult;
pub const ImageDimensions = image_viewer_mod.ImageDimensions;
pub const SAMPLE_SVG_IMAGE = image_viewer_mod.SAMPLE_SVG_IMAGE;
pub const isImagePath = image_viewer_mod.isImagePath;
pub const queryImageDimensions = image_viewer_mod.queryImageDimensions;
pub const drawImageThumbnail = image_viewer_mod.drawImageThumbnail;
pub const drawMarkdownImage = image_viewer_mod.drawMarkdownImage;
pub const AudioVisualizerMode = audio_player_mod.AudioVisualizerMode;
pub const AudioMetadata = audio_player_mod.AudioMetadata;
pub const AudioPlayerState = audio_player_mod.AudioPlayerState;
pub const AudioPlayerOptions = audio_player_mod.AudioPlayerOptions;
pub const AudioPlayerResult = audio_player_mod.AudioPlayerResult;
pub const isAudioPath = audio_player_mod.isAudioPath;
pub const detectAudioFormatBadge = audio_player_mod.detectAudioFormatBadge;
pub const SAMPLE_WAV_BYTES_LEN = audio_player_mod.SAMPLE_WAV_BYTES_LEN;
pub const generateSampleWav = audio_player_mod.generateSampleWav;
pub const VideoAspectRatio = video_player_mod.VideoAspectRatio;
pub const VideoMetadata = video_player_mod.VideoMetadata;
pub const VideoPlayerState = video_player_mod.VideoPlayerState;
pub const VideoPlayerOptions = video_player_mod.VideoPlayerOptions;
pub const VideoPlayerResult = video_player_mod.VideoPlayerResult;
pub const isVideoPath = video_player_mod.isVideoPath;
pub const detectVideoFormatBadge = video_player_mod.detectVideoFormatBadge;
pub const SAMPLE_MP4_HEADER_SIZE = video_player_mod.SAMPLE_MP4_HEADER_SIZE;
pub const generateSampleMp4Header = video_player_mod.generateSampleMp4Header;
pub const DevicePreset = app_simulator_mod.DevicePreset;
pub const Orientation = app_simulator_mod.Orientation;
pub const DeviceCategory = app_simulator_mod.DeviceCategory;
pub const AppSimulatorState = app_simulator_mod.AppSimulatorState;
pub const AppSimulatorOptions = app_simulator_mod.AppSimulatorOptions;
pub const AppSimulatorResult = app_simulator_mod.AppSimulatorResult;
pub const renderAppSimulator = app_simulator_mod.renderAppSimulator;
pub const FontSizes = app_runner_mod.FontSizes;
pub const FontSet = app_runner_mod.FontSet;
pub const AppCore = app_runner_mod.AppCore;
pub const runTwoPhaseFrame = app_runner_mod.runTwoPhaseFrame;
pub const renderToPng = app_runner_mod.renderToPng;
pub const BackendMode = graphics.BackendMode;
pub const FontRole = graphics.FontRole;
pub const UxMetrics = graphics.UxMetrics;
pub const Painter = graphics.Painter;
pub const NullPainter = graphics.NullPainter;
pub const SkiaPainter = painter_skia_mod.SkiaPainter;
pub const NativeWidgetKind = graphics.NativeWidgetKind;
pub const NativeButtonVariant = graphics.NativeButtonVariant;
pub const NativeWidgetDesc = graphics.NativeWidgetDesc;
pub const NativeWidgetEvent = graphics.NativeWidgetEvent;
pub const NativeWidgetEventKind = graphics.NativeWidgetEventKind;
pub const NativeWidgetBackend = graphics.NativeWidgetBackend;
pub const plugin_abi = platform.plugin_abi;
pub const plugin_sdk = platform.plugin_sdk;
pub const exportPlugin = app_runner_mod.exportPlugin;
pub const pluginHooks = app_runner_mod.pluginHooks;
pub const staticCallbacks = app_runner_mod.staticCallbacks;
pub const Reconciler = reconciler_mod.Reconciler;
pub const ReconcilerStats = reconciler_mod.ReconcilerStats;
pub const WidgetCommitEntry = reconciler_mod.WidgetCommitEntry;
pub const hashValueFields = reconciler_mod.hashValueFields;
pub const runSettledTwoPhaseFrame = reconciler_mod.runSettledTwoPhaseFrame;
pub const exportReconciledPlugin = reconciler_mod.exportReconciledPlugin;
pub const SplitNode = dock_mod.SplitNode;
pub const SplitTree = dock_mod.SplitTree;
pub const SplitTreeOptions = dock_mod.SplitTreeOptions;
pub const DockDropZone = dock_mod.DockDropZone;
pub const DockDropTarget = dock_mod.DockDropTarget;
pub const CompletedTabDrop = dock_mod.CompletedTabDrop;
pub const TabReorderSwap = dock_mod.TabReorderSwap;
pub const TabDragState = dock_mod.TabDragState;
pub const PaneTabGroup = dock_mod.PaneTabGroup;
pub const FrameLatchTape = frame_cache_mod.FrameLatchTape;
pub const FrameCacheTable = frame_cache_mod.FrameCacheTable;
pub const PdfCacheSlot = frame_cache_mod.PdfCacheSlot;
pub const WrappedLabelOptions = virtual_list_mod.WrappedLabelOptions;
pub const wrapPlainText = virtual_list_mod.wrapPlainText;
pub const VariableHeightCache = virtual_list_mod.VariableHeightCache;
pub const EntryHeightCache = virtual_list_mod.EntryHeightCache;
pub const InlineStepRowResult = cards_mod.InlineStepRowResult;
pub const StepCategory = cards_mod.StepCategory;
pub const StepRowOptions = cards_mod.StepRowOptions;
pub const StepRowResult = cards_mod.StepRowResult;
pub const ThinkingDisclosureOptions = cards_mod.ThinkingDisclosureOptions;
pub const ThinkingDisclosureResult = cards_mod.ThinkingDisclosureResult;
pub const extractThinkingPreviewLine = cards_mod.extractThinkingPreviewLine;
pub const elideTextToWidth = cards_mod.elideTextToWidth;
pub const leftElideTextToWidth = cards_mod.leftElideTextToWidth;
pub const CommandCardStatus = cards_mod.CommandCardStatus;
pub const CommandCardAction = cards_mod.CommandCardAction;
pub const CommandCardOptions = cards_mod.CommandCardOptions;
pub const CommandCardResult = cards_mod.CommandCardResult;
pub const parseRecommendedOptionLabel = cards_mod.parseRecommendedOptionLabel;
pub const measureSelectableOptionCardHeight = cards_mod.measureSelectableOptionCardHeight;
pub const SplitMenuItemResult = cards_mod.SplitMenuItemResult;
pub const AttachmentDisplayItem = cards_mod.AttachmentDisplayItem;
pub const AttachmentStripOptions = cards_mod.AttachmentStripOptions;
pub const Viewport2DState = stage_mod.Viewport2DState;
pub const CanvasStageOptions = stage_mod.CanvasStageOptions;
pub const CanvasStageScope = stage_mod.CanvasStageScope;
pub const ToastSeverity = inspector_mod.ToastSeverity;
pub const ToastItem = inspector_mod.ToastItem;
pub const ToastQueue = inspector_mod.ToastQueue;
pub const DataGridColumn = data_grid_mod.DataGridColumn;
pub const DataGridState = data_grid_mod.DataGridState;
pub const DataGridResult = data_grid_mod.DataGridResult;
pub const SparklineOptions = charts_mod.SparklineOptions;
pub const ChartSeries = charts_mod.ChartSeries;
pub const LineChartOptions = charts_mod.LineChartOptions;
pub const LineChartResult = charts_mod.LineChartResult;
pub const BarChartItem = charts_mod.BarChartItem;
pub const BarChartOptions = charts_mod.BarChartOptions;
pub const GraphPin = node_graph_mod.GraphPin;
pub const GraphNode = node_graph_mod.GraphNode;
pub const GraphEdge = node_graph_mod.GraphEdge;
pub const NodeGraphState = node_graph_mod.NodeGraphState;
pub const NodeGraphOptions = node_graph_mod.NodeGraphOptions;
pub const NodeGraphResult = node_graph_mod.NodeGraphResult;
pub const TreeInlineInputOptions = tree_view_mod.TreeInlineInputOptions;
pub const TreeInlineInputAction = tree_view_mod.TreeInlineInputAction;
pub const pathDepth = tree_view_mod.pathDepth;
pub const parentDirPath = tree_view_mod.parentDirPath;
pub const baseName = tree_view_mod.baseName;
pub const isPathVisibleInTree = tree_view_mod.isPathVisibleInTree;
pub const drawTreeIndentGuides = tree_view_mod.drawTreeIndentGuides;
pub const treeInlineInputRow = tree_view_mod.treeInlineInputRow;

pub const WidgetId = u64;
pub const CursorShape = platform.CursorShape;
pub const KeyCode = platform.KeyCode;

pub fn id(label: []const u8) WidgetId {
    return std.hash.Fnv1a_64.hash(label);
}

/// Computes a scoped `WidgetId` matching a sequence of `pushScope` / `pushId` string scopes followed by `raw_label`.
pub fn scopedIdPath(scopes: []const []const u8, raw_label: []const u8) WidgetId {
    var seed: u64 = 0;
    for (scopes, 0..) |s, idx| {
        var h = std.hash.Fnv1a_64.init();
        if (idx > 0) {
            h.update(std.mem.asBytes(&seed));
        }
        h.update(s);
        seed = h.final();
    }
    var h = std.hash.Fnv1a_64.init();
    if (scopes.len > 0) {
        h.update(std.mem.asBytes(&seed));
    }
    h.update(raw_label);
    const wid = h.final();
    return if (wid == 0) 1 else wid;
}

pub const indexOfIgnoreCasePos = command_registry_mod.indexOfIgnoreCasePos;
pub const containsIgnoreCase = command_registry_mod.containsIgnoreCase;
pub const fuzzyScore = command_registry_mod.fuzzyScore;
pub const scoreCommandMatch = command_registry_mod.scoreCommandMatch;
pub const matchesCommandQuery = command_registry_mod.matchesCommandQuery;
pub const primaryModName = command_registry_mod.primaryModName;
pub const localizeShortcutLabel = command_registry_mod.localizeShortcutLabel;
pub const KeybindingEntry = command_registry_mod.KeybindingEntry;
pub const KeyDispatchResult = command_registry_mod.KeyDispatchResult;
pub const KeybindingTable = command_registry_mod.KeybindingTable;
pub const Shortcut = command_registry_mod.Shortcut;
pub const KeyChord = command_registry_mod.KeyChord;
pub const CommandEntry = command_registry_mod.CommandEntry;
pub const matchShortcutInTable = command_registry_mod.matchShortcutInTable;
pub const keyCodeDisplayName = command_registry_mod.keyCodeDisplayName;

/// Insertion-sorts `items` in-place descending by their `.score` field.
pub fn sortByScoreDesc(comptime T: type, items: []T) void {
    if (items.len <= 1) return;
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const item = items[i];
        var j: usize = i;
        while (j > 0 and items[j - 1].score < item.score) : (j -= 1) {
            items[j] = items[j - 1];
        }
        items[j] = item;
    }
}

pub const BadgeSpec = struct {
    text: []const u8,
    bg_color: ?u32 = null,
    text_color: ?u32 = null,
    accent: bool = false,
};

const VisualStateSets: usize = 128;
const VisualStateWays: usize = 4;

pub const VisualStateSlot = struct {
    wid: WidgetId = 0,
    hash: u64 = 0,
    last_used_tick: u32 = 0,
};

pub const ButtonVariant = enum(u8) {
    primary,
    secondary,
    toolbar,
    danger,
};

pub const ButtonOptions = struct {
    w: Size = .fill,
    h: f32 = 36.0,
    id_override: ?[]const u8 = null,
    variant: ButtonVariant = .secondary,
    icon: ?Icon = null,
    icon_color: ?u32 = null,
    shortcut: []const u8 = "",
};

pub const ChipOptions = struct {
    w: ?f32 = null,
    min_w: f32 = 0.0,
    max_w: f32 = 10000.0,
    h: f32 = 22.0,
    active: bool = false,
    bordered: bool = false,
    mono: bool = false,
    pad_x: f32 = 8.0,
    icon: ?Icon = null,
};

pub const BannerSeverity = enum(u8) {
    info,
    warning,
    err,
};

pub const ListItemOptions = struct {
    label: []const u8,
    meta: []const u8 = "",
    meta_color: ?u32 = null,
    text_color: ?u32 = null,
    icon_text: []const u8 = "",
    icon_color: ?u32 = null,
    icon_bg: ?u32 = null,
    selected: bool = false,
    height: f32 = 22.0,
    mono_label: bool = false,
    indent_level: usize = 0,
    action_label: []const u8 = "",
    secondary_action_label: []const u8 = "",
};

pub const ListItemResult = struct {
    clicked: bool = false,
    right_clicked: bool = false,
    action_clicked: bool = false,
    secondary_action_clicked: bool = false,
};

/// Declarative item specification for `Context.contextMenu(...)` and `Context.contextMenuItem(...)`.
pub const ContextMenuItem = struct {
    label: []const u8 = "",
    shortcut: []const u8 = "",
    enabled: bool = true,
    separator: bool = false,
    danger: bool = false,
};

/// Persistent value-oriented state for a floating right-click context menu.
/// Safe to store inside `EditorState`, `EditorDocument`, or `useState` across `.dylib` hot-reloads.
pub const ContextMenuState = struct {
    open: bool = false,
    anchor_x: f32 = 0,
    anchor_y: f32 = 0,
    target_id: u64 = 0,
    opened_this_frame: bool = false,

    pub fn openAt(self: *ContextMenuState, x: f32, y: f32, target_id: u64) void {
        self.open = true;
        self.anchor_x = x;
        self.anchor_y = y;
        self.target_id = target_id;
        self.opened_this_frame = true;
    }

    pub fn close(self: *ContextMenuState) void {
        self.open = false;
        self.opened_this_frame = false;
    }
};

pub const DocumentTabResult = struct {
    clicked: bool = false,
    closed: bool = false,
    wid: WidgetId = 0,
    rect: c.sk_rect_t = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },
};

pub const BoxGuard = struct {
    ctx: *Context,
    rect: c.sk_rect_t,
    pub fn end(self: BoxGuard) void {
        self.ctx.endBox();
    }
};

pub const ScopedContainer = BoxGuard;

pub const OverlayGuard = struct {
    ctx: *Context,
    rect: c.sk_rect_t,
    pub fn end(self: OverlayGuard) void {
        if (self.ctx.stack_len > 1) {
            self.ctx.stack_len -= 1;
        }
        self.ctx.in_overlay = false;
    }
};

pub const ScrollGuard = struct {
    ctx: *Context,
    rect: c.sk_rect_t,
    pub fn end(self: ScrollGuard) void {
        self.ctx.endScrollBox();
    }
};

pub const IdGuard = struct {
    ctx: *Context,
    pub fn end(self: IdGuard) void {
        self.ctx.popId();
    }
};

pub const ScopeGuard = struct {
    ctx: *Context,
    pub fn end(self: ScopeGuard) void {
        self.ctx.popScope();
    }
};

pub const BackendGuard = struct {
    ctx: *Context,
    prev_mode: graphics.BackendMode,
    pub fn end(self: BackendGuard) void {
        self.ctx.backend_mode = self.prev_mode;
    }
};

/// Visible index range and top/bottom spacer heights for O(1) virtualized list rendering.
pub const VirtualRange = struct {
    first: usize,
    end: usize,
    top_spacer_h: f32,
    bottom_spacer_h: f32,
};

pub const PendingWidgetSelection = struct {
    wid: WidgetId = 0,
    sel: graphics.NativeWidgetSelection = .{},
};

pub const MaxPendingSelections: usize = 8;

pub const Context = struct {
    arena: std.mem.Allocator,
    canvas: Canvas,
    paint: Paint,
    font_title: Font,
    font_body: Font,
    font_mono: Font,
    font_h1: ?Font = null,
    font_h2: ?Font = null,
    font_h3: ?Font = null,
    font_body_bold: ?Font = null,
    font_body_italic: ?Font = null,
    font_body_bold_italic: ?Font = null,
    theme: Theme = .{},

    /// Optional pointer to the Host `PlatformContext` for React-style `useState` hooks & scopes.
    platform_ctx: ?*PlatformContext = null,

    /// Dual-backend rendering configuration and cross-platform UX tokens
    backend_mode: graphics.BackendMode = .skia,
    ux: graphics.UxMetrics = .{},
    font_sizes: graphics.FontSizes = .{},
    custom_painter: ?graphics.Painter = null,
    skia_painter_state: painter_skia_mod.SkiaPainter = .{},
    has_canvas: bool = true,
    has_skia_fonts: bool = true,
    force_painter_fallback: bool = false,
    native_staging_list: std.ArrayListUnmanaged(graphics.NativeWidgetDesc) = .empty,
    last_native_sync_hash: u64 = 0,
    had_synced_native_widgets: bool = false,

    pass: Pass = .paint,

    // Input state for the frame
    mouse_x: f32 = 0,
    mouse_y: f32 = 0,
    scroll_dx: f32 = 0,
    scroll_dy: f32 = 0,
    magnify_delta: f32 = 0,
    mouse_down: bool = false,
    mouse_pressed: bool = false,
    mouse_released: bool = false,
    mouse_click_count: u8 = 1,
    mouse_shift: bool = false,
    mouse_alt: bool = false,
    mouse_cmd: bool = false,
    mouse_ctrl: bool = false,
    right_mouse_down: bool = false,
    right_mouse_pressed: bool = false,
    right_mouse_released: bool = false,
    touch_mode: bool = false,
    touch_panning: bool = false,
    key_events: []const platform.KeyEvent = &.{},
    text_input: []const u8 = "",

    // Persistent interaction state across frames
    hot_id: WidgetId = 0,
    active_id: WidgetId = 0,
    focused_id: WidgetId = 0,
    select_all_wid: WidgetId = 0,
    native_select_all_wid: WidgetId = 0,
    pending_selections: [MaxPendingSelections]PendingWidgetSelection = @splat(.{}),
    pending_selection_count: u8 = 0,
    native_selections: [MaxPendingSelections]PendingWidgetSelection = @splat(.{}),
    native_selection_count: u8 = 0,
    prev_hot_id: WidgetId = 0,
    prev_active_id: WidgetId = 0,
    animating_this_frame: bool = false,
    drag_float_active_wid: WidgetId = 0,
    drag_float_last_mx: f32 = 0.0,

    // Fallback local scroll & text input state slots when running in standalone tests without a Host `PlatformContext`
    fallback_scroll_state: ScrollState = .{},
    fallback_text_input_state: TextInputState = .{},
    fallback_pdf_state: PdfViewState = .{},
    fallback_code_block_scroll_state: markdown_mod.CodeBlockScrollState = .{},
    fallback_disclosure_toggles: [64]u8 = @splat(0),
    fallback_anim_slots: [32]struct { wid: WidgetId = 0, value: f32 = 0.0 } = @splat(.{}),
    fallback_copy_feedback_slots: [32]struct { wid: WidgetId = 0, state: CopyFeedbackState = .{} } = @splat(.{}),

    // Damage tracking (accumulated during `.input` pass, used to cull during `.paint` pass)
    root_rect: c.sk_rect_t = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },
    dirty_rect: ?c.sk_rect_t = null,
    damage_list: DamageList = .{},
    clip_damage: ?c.sk_rect_t = null,
    blocking_overlay_rect: ?c.sk_rect_t = null,
    blocking_overlay_rects: [8]c.sk_rect_t = undefined,
    blocking_overlay_count: u8 = 0,
    retained_overlay_rects: [8]c.sk_rect_t = undefined,
    retained_overlay_count: u8 = 0,
    frame_registered_overlays: [8]c.sk_rect_t = undefined,
    frame_registered_overlay_count: u8 = 0,
    in_overlay: bool = false,
    overlay_box_seq: u32 = 0,
    last_dropdown_rect: c.sk_rect_t = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },
    dropdown_overlay_rect: ?c.sk_rect_t = null,
    prev_dropdown_overlay_rect: ?c.sk_rect_t = null,

    // Direct-mapped 512-slot `SkTextBlob` + width cache
    text_cache: TextCache = .{},

    // Zero-allocation hierarchical Widget ID stack (`pushId` / `popId`)
    id_stack: [16]u64 = undefined,
    id_stack_len: usize = 0,

    // Layout container stack
    stack: [16]LayoutContainer = undefined,
    stack_len: usize = 0,
    pass_rect_count: usize = 0,
    last_input_rect_count: usize = 0,
    last_paint_rect_count: usize = 0,

    // Per-frame Markdown block AST & bubble layout caches (shared between Pass.input and Pass.paint in the same frame arena)
    last_md_source_ptr: ?[*]const u8 = null,
    last_md_source_len: usize = 0,
    last_md_blocks: []markdown_mod.Block = &.{},
    md_cache_slots: [64]markdown_mod.MdBlockCacheSlot = @splat(.{}),
    md_cache_next: u8 = 0,
    md_bubble_slots: [32]markdown_mod.MdBubbleCacheSlot = @splat(.{}),
    md_bubble_next: u8 = 0,
    md_zoom_fonts: ?markdown_mod.ScaledMarkdownFonts = null,

    // Per-frame latch tape and multi-slot computed value cache (shared between Pass.input and Pass.paint)
    latch_tape: FrameLatchTape = .{},
    frame_cache: FrameCacheTable = .{},

    // Per-frame 4-way LRU PDF document parse cache (shared between Pass.input and Pass.paint in the same frame arena)
    pdf_cache_slots: [4]PdfCacheSlot = @splat(.{}),
    pdf_cache_tick: u32 = 0,

    // Deferred top-most context menu paint descriptor for built-in textFieldEx / textArea right-click menus
    deferred_text_menu_rect: ?c.sk_rect_t = null,
    deferred_text_menu_items: [6]ContextMenuItem = undefined,
    deferred_text_menu_len: usize = 0,
    deferred_text_menu_hot_idx: ?usize = null,

    // 4-way set-associative retained visual-state cache for data-driven partial damage tracking
    visual_state_slots: [VisualStateSets * VisualStateWays]VisualStateSlot = @splat(.{}),
    visual_state_tick: u32 = 0,

    // Optional two-pass settling & retained commit/staging reconciler (`src/ui/reconciler.zig`)
    reconciler: ?*reconciler_mod.Reconciler = null,
    state_generation: u64 = 0,
    settle_requested: bool = false,
    in_settle_pass: bool = false,

    pub fn initNative(arena: std.mem.Allocator, ctx: ?*PlatformContext, sizes: graphics.FontSizes) Context {
        return .{
            .arena = arena,
            .canvas = undefined,
            .paint = undefined,
            .font_title = undefined,
            .font_body = undefined,
            .font_mono = undefined,
            .platform_ctx = ctx,
            .backend_mode = if (ctx) |p| p.backend_mode else .native,
            .font_sizes = sizes,
            .has_canvas = false,
            .has_skia_fonts = false,
        };
    }

    pub fn deinit(self: *Context) void {
        if (self.md_zoom_fonts) |*zf| {
            zf.deinit();
            self.md_zoom_fonts = null;
        }
        self.text_cache.deinit();
    }

    pub fn withBackend(self: *Context, mode: graphics.BackendMode) BackendGuard {
        const prev = self.backend_mode;
        self.backend_mode = mode;
        return .{ .ctx = self, .prev_mode = prev };
    }

    pub fn setPainter(self: *Context, p: ?graphics.Painter) void {
        self.custom_painter = p;
    }

    pub fn painter(self: *Context) graphics.Painter {
        if (self.custom_painter) |cp| return cp;
        return self.skia_painter_state.painter(self);
    }

    pub fn fontForRole(self: *const Context, role: graphics.FontRole) Font {
        return switch (role) {
            .h1 => self.font_h1 orelse self.font_title,
            .h2 => self.font_h2 orelse self.font_title,
            .h3 => self.font_h3 orelse self.font_title,
            .title => self.font_title,
            .body => self.font_body,
            .body_bold => self.font_body_bold orelse self.font_body,
            .body_italic => self.font_body_italic orelse self.font_body,
            .body_bold_italic => self.font_body_bold_italic orelse self.font_body,
            .mono, .code => self.font_mono,
        };
    }

    pub fn measureTextRole(self: *Context, role: graphics.FontRole, text: []const u8) f32 {
        if (self.custom_painter) |cp| {
            return cp.measureText(role, text);
        }
        if (self.backend_mode == .native or !self.has_skia_fonts) {
            if (self.platform_ctx) |pctx| {
                if (pctx.measureNativeText(role, self.font_sizes.sizeForRole(role), text)) |w| {
                    return w;
                }
            }
            return self.font_sizes.estimateTextWidth(role, text);
        }
        return self.measureTextCached(self.fontForRole(role), text);
    }

    pub fn measureTextCached(self: *Context, font: Font, text: []const u8) f32 {
        if (!self.has_skia_fonts) {
            return self.font_sizes.estimateTextWidth(.body, text);
        }
        return self.text_cache.measure(font, text);
    }

    pub fn drawTextCached(self: *Context, font: Font, text: []const u8, x: f32, y: f32) void {
        if (!self.has_canvas or !self.has_skia_fonts) return;
        self.text_cache.draw(self.canvas, self.paint, font, text, x, y);
    }

    pub fn getTextCacheStats(self: *const Context) TextCacheStats {
        return self.text_cache.getStats();
    }

    pub fn resetTextCacheStats(self: *Context) void {
        self.text_cache.resetStats();
    }

    // ========================================================================
    // React Fast Refresh-Style Scoped State Hooks (`useState`)
    // ========================================================================

    pub fn pushScope(self: *Context, scope_name: []const u8) void {
        if (self.platform_ctx) |pctx| {
            pctx.pushScope(scope_name);
        }
        self.pushId(scope_name);
    }

    pub fn popScope(self: *Context) void {
        if (self.platform_ctx) |pctx| {
            pctx.popScope();
        }
        self.popId();
    }

    pub fn scopedState(self: *Context, scope_name: []const u8) ScopeGuard {
        self.pushScope(scope_name);
        return .{ .ctx = self };
    }

    /// Push a numeric or string disambiguator onto the Widget ID stack (for loop items without `fmt` allocations).
    pub fn pushId(self: *Context, value: anytype) void {
        const T = @TypeOf(value);
        var h = std.hash.Fnv1a_64.init();
        if (self.id_stack_len > 0) {
            const parent_seed = self.id_stack[self.id_stack_len - 1];
            h.update(std.mem.asBytes(&parent_seed));
        }
        switch (@typeInfo(T)) {
            .int, .comptime_int => {
                const v: u64 = @intCast(value);
                h.update(std.mem.asBytes(&v));
            },
            .pointer => {
                const slice: []const u8 = value;
                h.update(slice);
            },
            else => {
                h.update(std.mem.asBytes(&value));
            },
        }
        if (self.id_stack_len < self.id_stack.len) {
            self.id_stack[self.id_stack_len] = h.final();
            self.id_stack_len += 1;
        }
    }

    pub fn popId(self: *Context) void {
        if (self.id_stack_len > 0) {
            self.id_stack_len -= 1;
        }
    }

    pub fn scopedId(self: *Context, value: anytype) IdGuard {
        self.pushId(value);
        return .{ .ctx = self };
    }

    /// Resolves a widget label like `"Save"` or `"Reset##file_1"` into a scoped `WidgetId` and display slice.
    pub fn resolveIdAndLabel(self: *const Context, raw_label: []const u8) struct { wid: WidgetId, display: []const u8 } {
        var h = std.hash.Fnv1a_64.init();
        if (self.id_stack_len > 0) {
            const seed = self.id_stack[self.id_stack_len - 1];
            h.update(std.mem.asBytes(&seed));
        }
        h.update(raw_label);
        const wid = h.final();
        const final_wid = if (wid == 0) 1 else wid;
        if (self.platform_ctx) |pctx| {
            pctx.recordUiWidget(final_wid, raw_label, @truncate(self.id_stack_len));
        }
        const display = if (std.mem.indexOfPos(u8, raw_label, 0, "##")) |sep|
            raw_label[0..sep]
        else
            raw_label;
        return .{ .wid = final_wid, .display = display };
    }

    /// Focuses `wid` and schedules all text inside that `textFieldEx` / `textArea` to be selected
    /// on the current or next `.input` pass.
    pub fn focusAndSelectAll(self: *Context, wid: WidgetId) void {
        const target = if (wid == 0) 1 else wid;
        self.focused_id = target;
        self.select_all_wid = target;
    }

    /// Programs a selection range (in UTF-8 byte offsets) on the target `textAreaEx` (`text_view`)
    /// and latches it through any same-frame settle pass until synced to the native host.
    pub fn setSelection(self: *Context, wid: WidgetId, anchor: u32, cursor: u32) void {
        const target = if (wid == 0) 1 else wid;
        const val = graphics.NativeWidgetSelection{ .anchor = anchor, .cursor = cursor };
        for (self.pending_selections[0..self.pending_selection_count]) |*slot| {
            if (slot.wid == target) {
                slot.sel = val;
                return;
            }
        }
        if (self.pending_selection_count < MaxPendingSelections) {
            self.pending_selections[self.pending_selection_count] = .{ .wid = target, .sel = val };
            self.pending_selection_count += 1;
        } else {
            self.pending_selections[MaxPendingSelections - 1] = .{ .wid = target, .sel = val };
        }
    }

    fn consumePendingSelection(self: *Context, wid: WidgetId) ?graphics.NativeWidgetSelection {
        var i: usize = 0;
        while (i < self.pending_selection_count) : (i += 1) {
            if (self.pending_selections[i].wid == wid) {
                const val = self.pending_selections[i].sel;
                var j = i;
                while (j + 1 < self.pending_selection_count) : (j += 1) {
                    self.pending_selections[j] = self.pending_selections[j + 1];
                }
                self.pending_selection_count -= 1;
                self.pending_selections[self.pending_selection_count] = .{};
                return val;
            }
        }
        return null;
    }

    fn setNativeSelection(self: *Context, wid: WidgetId, anchor: u32, cursor: u32) void {
        const val = graphics.NativeWidgetSelection{ .anchor = anchor, .cursor = cursor };
        for (self.native_selections[0..self.native_selection_count]) |*slot| {
            if (slot.wid == wid) {
                slot.sel = val;
                return;
            }
        }
        if (self.native_selection_count < MaxPendingSelections) {
            self.native_selections[self.native_selection_count] = .{ .wid = wid, .sel = val };
            self.native_selection_count += 1;
        } else {
            self.native_selections[MaxPendingSelections - 1] = .{ .wid = wid, .sel = val };
        }
    }

    fn getNativeSelection(self: *const Context, wid: WidgetId) ?graphics.NativeWidgetSelection {
        for (self.native_selections[0..self.native_selection_count]) |slot| {
            if (slot.wid == wid) return slot.sel;
        }
        return null;
    }

    /// Focuses a widget identified by `raw_label` inside the given `scopes` chain, combined with any currently active scopes on `self`.
    pub fn focusScoped(self: *Context, scopes: []const []const u8, raw_label: []const u8) void {
        var seed: u64 = if (self.id_stack_len > 0) self.id_stack[self.id_stack_len - 1] else 0;
        var has_seed = (self.id_stack_len > 0);
        for (scopes) |s| {
            var h = std.hash.Fnv1a_64.init();
            if (has_seed) {
                h.update(std.mem.asBytes(&seed));
            }
            h.update(s);
            seed = h.final();
            has_seed = true;
        }
        var h = std.hash.Fnv1a_64.init();
        if (has_seed) {
            h.update(std.mem.asBytes(&seed));
        }
        h.update(raw_label);
        const wid = h.final();
        self.focused_id = if (wid == 0) 1 else wid;
    }

    /// Focuses a widget identified by `raw_label` inside the given `scopes` chain (combined with any currently active scopes on `self`)
    /// and selects all text inside that `textFieldEx` / `textArea`.
    pub fn focusScopedAndSelectAll(self: *Context, scopes: []const []const u8, raw_label: []const u8) void {
        self.focusScoped(scopes, raw_label);
        self.select_all_wid = self.focused_id;
    }

    pub const CopyFeedbackState = struct {
        copied_until_ns: u64 = 0,
        is_active: bool = false,
    };

    /// Returns a value-typed `CopyFeedbackState` persisted via `useState` when `platform_ctx`
    /// is bound, or a per-widget fallback slot in standalone headless unit tests.
    pub fn useCopyFeedbackState(self: *Context, key: []const u8, wid: WidgetId) *CopyFeedbackState {
        if (self.platform_ctx != null) {
            return self.useState(CopyFeedbackState, key, .{});
        }
        const target_wid = if (wid == 0) 1 else wid;
        const slot_idx: usize = @as(usize, @truncate(target_wid)) & (self.fallback_copy_feedback_slots.len - 1);
        const slot = &self.fallback_copy_feedback_slots[slot_idx];
        if (slot.wid != target_wid) {
            slot.* = .{ .wid = target_wid, .state = .{} };
        }
        return &slot.state;
    }

    /// Tracks click/hover interaction and `1.5s` brief `"✓ Copied"` feedback for inline copy buttons
    /// without consuming layout rects. Safe to call before `shouldPaint`.
    pub fn pollCopyFeedback(
        self: *Context,
        key: []const u8,
        wid: WidgetId,
        hit_rect: c.sk_rect_t,
        dirty_rect: c.sk_rect_t,
    ) struct { clicked: bool, hovered: bool, show_copied: bool } {
        const state = self.useCopyFeedbackState(key, wid);
        const clicked = self.trackInteraction(wid, hit_rect, dirty_rect);
        const hovered = (self.hot_id == wid);
        if (self.pass == .input) {
            const now_ns = platform.profiler.nowNs();
            if (clicked) {
                state.copied_until_ns = now_ns + 1_500 * std.time.ns_per_ms;
                self.invalidateWindow();
            }
            const active_now = (state.copied_until_ns > now_ns);
            if (active_now != state.is_active) {
                state.is_active = active_now;
                self.markDirty(dirty_rect);
            }
            if (active_now) {
                self.animating_this_frame = true;
            }
        }
        return .{
            .clicked = clicked,
            .hovered = hovered,
            .show_copied = state.is_active,
        };
    }

    /// React-style `useState`: returns a zero-overhead `*T` pointer stored in the Host KV map.
    /// Scoped to the current `pushScope` stack; survives `.dylib` hot-reloads and automatically
    /// resets to `default` if `T`'s type or struct fields change.
    pub fn useState(self: *Context, comptime T: type, key: []const u8, default: T) *T {
        const pctx = self.platform_ctx orelse @panic("ui.Context.platform_ctx must be set to call useState");
        return pctx.useState(T, key, default);
    }

    /// Removes a state key in the current scope from the Host KV map if present.
    pub fn removeState(self: *Context, key: []const u8) bool {
        const pctx = self.platform_ctx orelse return false;
        return pctx.removeState(key);
    }

    /// Latches `val` (`bool`, integers, enums, floats up to 8 bytes) during `Pass.input` and replays
    /// the exact recorded value during `Pass.paint`, preventing mid-frame state mutations in `.input`
    /// from causing layout branch divergence in `.paint`.
    pub fn latch(self: *Context, comptime T: type, val: T) T {
        return self.latch_tape.latch(T, self.pass, val);
    }

    /// Latches `slice.len` during `Pass.input` and returns `slice[0..@min(latched, slice.len)]`
    /// during `Pass.paint`, keeping two-phase item iteration count-identical even when items are appended.
    pub fn latchSlice(self: *Context, comptime T: type, slice: []const T) []const T {
        return self.latch_tape.latchSlice(T, self.pass, slice);
    }

    /// Mutable counterpart to `latchSlice`.
    pub fn latchSliceMut(self: *Context, comptime T: type, slice: []T) []T {
        return self.latch_tape.latchSliceMut(T, self.pass, slice);
    }

    /// Memoizes a per-frame computed value of type `T` in `self.arena` across `Pass.input` and `Pass.paint`.
    /// Keyed by the FNV-1a hash of the current `id_stack` + `key`.
    pub fn useFrameCache(
        self: *Context,
        comptime T: type,
        key: []const u8,
        ctx: anytype,
        comptime computeFn: anytype,
    ) *T {
        const resolved = self.resolveIdAndLabel(key);
        return self.frame_cache.getOrCompute(T, self.arena, resolved.wid, ctx, computeFn);
    }

    pub fn beginPass(
        self: *Context,
        pass: Pass,
        arena: std.mem.Allocator,
        canvas: Canvas,
        root_rect: c.sk_rect_t,
        mouse_x: f32,
        mouse_y: f32,
        mouse_down: bool,
        mouse_pressed: bool,
        mouse_released: bool,
    ) void {
        self.pass = pass;
        self.arena = arena;
        declarative_mod.setFrameArena(arena);
        self.canvas = canvas;
        self.root_rect = root_rect;
        self.mouse_x = mouse_x;
        self.mouse_y = mouse_y;
        self.mouse_down = mouse_down;
        self.mouse_pressed = mouse_pressed;
        self.mouse_released = mouse_released;
        if (self.platform_ctx) |pctx| {
            self.scroll_dx = pctx.scroll_dx;
            self.scroll_dy = pctx.scroll_dy;
            self.magnify_delta = pctx.magnify_delta;
            self.mouse_click_count = if (pctx.mouse_click_count > 0) pctx.mouse_click_count else 1;
            self.mouse_shift = pctx.mouse_shift;
            self.mouse_alt = pctx.mouse_alt;
            self.mouse_cmd = pctx.mouse_cmd;
            self.mouse_ctrl = pctx.mouse_ctrl;
            self.right_mouse_down = pctx.right_mouse_down;
            self.right_mouse_pressed = pctx.right_mouse_pressed;
            self.right_mouse_released = pctx.right_mouse_released;
            self.touch_mode = pctx.is_touch_mode;
            self.touch_panning = pctx.touch_panning;
            self.key_events = pctx.keyEvents();
            self.text_input = pctx.textInput();
            pctx.resetScopes();
            pctx.breadcrumbs.ui_pass = if (pass == .input) 1 else 2;
            pctx.breadcrumbs.ui_rect_count = 0;
            pctx.breadcrumbs.ui_last_widget_len = 0;
            pctx.breadcrumbs.ui_id_depth = 0;
        }
        self.stack_len = 0;
        self.id_stack_len = 0;
        self.pass_rect_count = 0;
        self.in_overlay = false;
        self.overlay_box_seq = 0;

        if (pass == .input) {
            if (self.platform_ctx) |pctx| pctx.resetSashHitRects();
            self.native_staging_list = .empty;
            self.prev_hot_id = self.hot_id;
            self.prev_active_id = self.active_id;
            self.hot_id = 0;
            self.animating_this_frame = false;
            self.dirty_rect = null;
            self.damage_list.clear();
            self.clip_damage = null;
            self.latch_tape.resetForInput();
            self.frame_cache.clear();
            self.last_md_source_ptr = null;
            self.last_md_source_len = 0;
            self.last_md_blocks = &.{};
            self.md_cache_slots = @splat(.{});
            self.md_cache_next = 0;
            self.md_bubble_slots = @splat(.{});
            self.md_bubble_next = 0;
            self.pdf_cache_slots = @splat(.{});
            self.pdf_cache_tick = 0;
            self.deferred_text_menu_rect = null;
            self.deferred_text_menu_len = 0;
            self.deferred_text_menu_hot_idx = null;
            self.prev_dropdown_overlay_rect = self.dropdown_overlay_rect;
            self.dropdown_overlay_rect = null;
            self.blocking_overlay_rect = null;
            self.blocking_overlay_count = 0;
            self.retained_overlay_count = self.frame_registered_overlay_count;
            for (0..self.frame_registered_overlay_count) |ov_i| {
                self.retained_overlay_rects[ov_i] = self.frame_registered_overlays[ov_i];
            }
            self.frame_registered_overlay_count = 0;
        } else {
            self.latch_tape.rewindForPaint();
            self.deferred_text_menu_rect = null;
            self.deferred_text_menu_len = 0;
            self.deferred_text_menu_hot_idx = null;
        }

        self.pushContainer(root_rect, .{
            .direction = .column,
            .padding = Padding.all(0),
            .gap = 0,
        });
        if (pass == .input) {
            if (self.prev_dropdown_overlay_rect) |prev_ov| {
                self.markDirty(Rect.outset(prev_ov, 8.0, 8.0));
            }
        }
    }

    pub fn endPass(self: *Context) void {
        std.debug.assert(self.stack_len == 1);
        std.debug.assert(self.id_stack_len == 0);
        declarative_mod.setFrameArena(null);
        if (self.platform_ctx) |pctx| {
            pctx.breadcrumbs.ui_pass = 0;
            pctx.breadcrumbs.ui_id_depth = 0;
        }
        if (self.pass == .input) {
            if (self.native_staging_list.items.len > 0) {
                var write_idx: usize = 0;
                for (self.native_staging_list.items) |item| {
                    if (!item.flags.in_overlay and self.isOccludedBySkiaOverlay(item.bounds)) {
                        self.markDirty(item.bounds);
                        if (!item.flags.hidden) continue;
                    }
                    self.native_staging_list.items[write_idx] = item;
                    write_idx += 1;
                }
                self.native_staging_list.items.len = write_idx;
            }
            self.last_input_rect_count = self.pass_rect_count;
            if (!self.mouse_down) {
                self.active_id = 0;
            }
        } else {
            if (self.has_canvas) {
                if (self.deferred_text_menu_rect) |m_rect| {
                    self.paintDeferredTextContextMenu(
                        m_rect,
                        self.deferred_text_menu_items[0..self.deferred_text_menu_len],
                        self.deferred_text_menu_hot_idx,
                    );
                }
            }
            self.last_paint_rect_count = self.pass_rect_count;
        }
        self.stack_len = 0;
    }

    /// Backwards-compatible single-pass helper for simple tests.
    pub fn beginFrame(
        self: *Context,
        arena: std.mem.Allocator,
        canvas: Canvas,
        root_rect: c.sk_rect_t,
        mouse_x: f32,
        mouse_y: f32,
        mouse_down: bool,
        mouse_pressed: bool,
        mouse_released: bool,
    ) void {
        self.beginPass(.input, arena, canvas, root_rect, mouse_x, mouse_y, mouse_down, mouse_pressed, mouse_released);
    }

    pub fn endFrame(self: *Context) void {
        self.endPass();
    }

    pub inline fn isTouchMode(self: *const Context) bool {
        return self.touch_mode;
    }

    pub fn requestSoftKeyboard(self: *const Context, show: bool) void {
        if (!self.isTouchMode()) return;
        if (self.platform_ctx) |pctx| {
            pctx.triggerWindowAction(
                if (show) platform.PlatformContext.ActionShowSoftKeyboard else platform.PlatformContext.ActionHideSoftKeyboard,
                0,
                0,
            );
        }
    }

    pub fn windowId(self: *const Context) u32 {
        if (self.platform_ctx) |pctx| {
            return pctx.window_id;
        }
        return 0;
    }

    pub fn createNewWindow(self: *const Context, workspace_path: []const u8) bool {
        if (self.platform_ctx) |pctx| {
            return pctx.createNewWindow(workspace_path);
        }
        return false;
    }

    pub fn closeWindow(self: *const Context) void {
        if (self.platform_ctx) |pctx| {
            pctx.closeWindow();
        }
    }

    pub fn markDirty(self: *Context, rect: c.sk_rect_t) void {
        const clamped = self.clampToActiveScrollViewport(Rect.outset(rect, 3.0, 3.0));
        if (clamped.right <= clamped.left or clamped.bottom <= clamped.top) return;

        self.damage_list.add(clamped);
        if (self.dirty_rect) |existing| {
            self.dirty_rect = Rect.unionRect(existing, clamped);
        } else {
            self.dirty_rect = clamped;
        }
    }

    /// Marks the entire window root rectangle dirty (e.g. when switching tabs or mutating shared state).
    pub fn invalidateWindow(self: *Context) void {
        if (self.pass == .input) {
            self.dirty_rect = self.root_rect;
            self.damage_list.clear();
            self.damage_list.add(self.root_rect);
        }
    }

    /// Marks the window dirty and schedules one immediate follow-up frame (`Pass.input` + `Pass.paint`).
    /// Use when an interaction mutates state after an upstream container, `latch`, or cached view
    /// list has already committed to the current frame's layout.
    pub fn requestNextFrame(self: *Context) void {
        if (self.pass == .input) {
            if (self.reconciler != null) {
                self.notifyStateChanged();
                return;
            }
            self.animating_this_frame = true;
            self.invalidateWindow();
            if (self.platform_ctx) |pctx| {
                pctx.needs_continuous_redraw = true;
            }
        }
    }

    /// Returns the sum of damaged rectangle areas in `damage_list` (or `dirty_rect` area).
    pub fn dirtyArea(self: *const Context) f32 {
        if (self.damage_list.len > 0) {
            return self.damage_list.totalArea();
        }
        if (self.dirty_rect) |d| {
            return Rect.area(d);
        }
        return 0.0;
    }

    pub fn shouldPaint(self: *const Context, rect: c.sk_rect_t) bool {
        if (comptime !enable_skia) {
            if (self.custom_painter == null) return false;
        }
        if (self.pass != .paint) return false;
        if (!self.has_canvas and self.custom_painter == null) return false;
        const visible = self.clampToActiveScrollViewport(rect);
        if (visible.right <= visible.left or visible.bottom <= visible.top) return false;
        const test_rect = if (self.reconciler != null) Rect.outset(visible, 2.0, 2.0) else visible;
        if (self.damage_list.len > 0 and !self.damage_list.intersects(test_rect)) {
            return false;
        }
        if (self.clip_damage) |dmg| {
            return Rect.intersects(test_rect, dmg);
        }
        return true;
    }

    pub fn isOccludedBySkiaOverlay(self: *const Context, rect: c.sk_rect_t) bool {
        if (comptime !enable_skia) return false;
        if (self.in_overlay) return false;
        if (self.backend_mode == .native and !self.force_painter_fallback) return false;
        if (self.dropdown_overlay_rect) |dr| {
            if (Rect.intersects(rect, dr)) return true;
        }
        if (self.blocking_overlay_rect) |br| {
            if (Rect.intersects(rect, br)) return true;
        }
        for (self.blocking_overlay_rects[0..self.blocking_overlay_count]) |br| {
            if (Rect.intersects(rect, br)) return true;
        }
        for (self.retained_overlay_rects[0..self.retained_overlay_count]) |rr| {
            if (Rect.intersects(rect, rr)) return true;
        }
        for (self.frame_registered_overlays[0..self.frame_registered_overlay_count]) |fr| {
            if (Rect.intersects(rect, fr)) return true;
        }
        return false;
    }

    pub fn useNativeForSurface(self: *const Context, rect: c.sk_rect_t) bool {
        if (comptime !enable_skia) return true;
        return self.backend_mode == .native and !self.force_painter_fallback and !self.isOccludedBySkiaOverlay(rect);
    }

    pub fn useNativeForControl(self: *const Context, rect: c.sk_rect_t) bool {
        if (comptime !enable_skia) return true;
        return (self.backend_mode == .native or self.backend_mode == .hybrid) and !self.force_painter_fallback and !self.isOccludedBySkiaOverlay(rect);
    }

    pub fn emitNativeWidget(self: *Context, desc: graphics.NativeWidgetDesc) void {
        if (self.pass != .input) return;
        var owned = desc;
        const txt = desc.textSlice();
        if (txt.len > 0) {
            if (self.arena.dupe(u8, txt)) |copy| {
                owned.text_ptr = copy.ptr;
                owned.text_len = copy.len;
            } else |_| {}
        }
        const aux = desc.auxTextSlice();
        if (aux.len > 0) {
            if (self.arena.dupe(u8, aux)) |copy| {
                owned.aux_text_ptr = copy.ptr;
                owned.aux_text_len = copy.len;
            } else |_| {}
        }
        self.native_staging_list.append(self.arena, owned) catch {};
    }

    pub fn syncNativeWidgetsToHost(self: *Context) bool {
        const pctx = self.platform_ctx orelse return false;
        defer {
            self.native_select_all_wid = 0;
            self.native_selection_count = 0;
        }
        const items = self.native_staging_list.items;
        if (items.len == 0) {
            if (!self.had_synced_native_widgets) return false;
            pctx.syncNativeWidgets(&.{}, self.theme.toPalette());
            self.had_synced_native_widgets = false;
            self.last_native_sync_hash = 0;
            return true;
        }
        const digest = graphics.NativeWidgetDesc.computeDigest(items);
        if (self.had_synced_native_widgets and digest == self.last_native_sync_hash) {
            return false;
        }
        pctx.syncNativeWidgets(items, self.theme.toPalette());
        self.last_native_sync_hash = digest;
        self.had_synced_native_widgets = true;
        return true;
    }

    pub fn notifyStateChanged(self: *Context) void {
        self.state_generation +%= 1;
        self.settle_requested = true;
    }

    pub fn activeClipRect(self: *const Context) c.sk_rect_t {
        return self.clampToActiveScrollViewport(self.root_rect);
    }

    pub fn structuralAutoWid(self: *const Context, kind_tag: u64) WidgetId {
        var h = std.hash.Fnv1a_64.init();
        if (self.id_stack_len > 0) {
            const seed = self.id_stack[self.id_stack_len - 1];
            h.update(std.mem.asBytes(&seed));
        }
        h.update(std.mem.asBytes(&kind_tag));
        const overlay_flag: u8 = @intFromBool(self.in_overlay);
        h.update(&.{overlay_flag});
        if (self.in_overlay) {
            h.update(std.mem.asBytes(&self.overlay_box_seq));
        }
        const depth: usize = @min(self.stack_len, self.stack.len);
        h.update(std.mem.asBytes(&depth));
        for (self.stack[0..depth]) |c_item| {
            h.update(std.mem.asBytes(&c_item.item_count));
        }
        const raw = h.final();
        return if (raw == 0) 1 else raw;
    }

    pub fn recordReconcilerWidget(
        self: *Context,
        wid: WidgetId,
        bounds: c.sk_rect_t,
        visual_hash: u64,
    ) void {
        if (self.pass != .input) return;
        if (self.reconciler) |rec| {
            const z: u32 = if (self.in_overlay) 1 else 0;
            rec.recordWidget(wid, bounds, self.activeClipRect(), visual_hash, z);
        }
    }

    /// Opens a native OS folder-picker dialog via `PlatformContext.pickFolderModal`,
    /// flushing queued keyboard/text events before and after so modal runloops cannot re-trigger shortcuts.
    pub fn pickFolderDialog(self: *Context, out_buf: []u8) ?[]const u8 {
        const pctx = self.platform_ctx orelse return null;
        pctx.pauseWatchdog();
        defer pctx.resumeWatchdog();
        self.key_events = &.{};
        self.text_input = "";
        const res = pctx.pickFolderModal(out_buf);
        self.key_events = &.{};
        self.text_input = "";
        self.invalidateWindow();
        return res;
    }

    /// Opens a native OS file-open dialog via `PlatformContext.pickFileModal`,
    /// flushing queued keyboard/text events before and after.
    pub fn pickFileDialog(self: *Context, out_buf: []u8) ?[]const u8 {
        const pctx = self.platform_ctx orelse return null;
        pctx.pauseWatchdog();
        defer pctx.resumeWatchdog();
        self.key_events = &.{};
        self.text_input = "";
        const res = pctx.pickFileModal(out_buf);
        self.key_events = &.{};
        self.text_input = "";
        self.invalidateWindow();
        return res;
    }

    /// Opens a native OS file-save dialog via `PlatformContext.saveFileModal`,
    /// flushing queued keyboard/text events before and after.
    pub fn saveFileDialog(self: *Context, out_buf: []u8) ?[]const u8 {
        const pctx = self.platform_ctx orelse return null;
        pctx.pauseWatchdog();
        defer pctx.resumeWatchdog();
        self.key_events = &.{};
        self.text_input = "";
        const res = pctx.saveFileModal(out_buf);
        self.key_events = &.{};
        self.text_input = "";
        self.invalidateWindow();
        return res;
    }

    /// Clips `self.canvas` to the exact union of dirty rectangles in `self.damage_list`
    /// (or `fallback_rect` when `damage_list` has a single rect) so container and scroll-panel
    /// background fills never overwrite undamaged pixels between disjoint damage regions.
    pub fn clipCanvasToDamage(self: *Context, fallback_rect: c.sk_rect_t) void {
        if (!self.has_canvas) return;
        if (self.damage_list.len > 1) {
            if (skia.PathBuilder.init()) |pb| {
                defer pb.deinit();
                for (self.damage_list.rects[0..self.damage_list.len]) |d| {
                    pb.addRect(d);
                }
                if (pb.detach()) |path| {
                    defer path.deinit();
                    self.canvas.clipPath(path, .intersect, false);
                    return;
                } else |_| {}
            } else |_| {}
        }
        self.canvas.clipRect(fallback_rect, .intersect, false);
    }

    fn clampToActiveScrollViewport(self: *const Context, rect: c.sk_rect_t) c.sk_rect_t {
        var r = rect;
        var idx = self.stack_len;
        while (idx > 0) {
            idx -= 1;
            const container = &self.stack[idx];
            if (container.is_scroll) {
                r.left = @max(r.left, container.bounds.left);
                r.top = @max(r.top, container.bounds.top);
                r.right = @min(r.right, container.bounds.right);
                r.bottom = @min(r.bottom, container.bounds.bottom);
            }
        }
        return r;
    }

    /// Returns `true` when `rect` intersects the active scroll viewport (or window viewport).
    pub fn isRectInViewport(self: *const Context, rect: c.sk_rect_t) bool {
        const visible = self.clampToActiveScrollViewport(rect);
        return visible.right > visible.left and visible.bottom > visible.top;
    }

    /// Returns the vertical `[top, bottom]` bounds of the active scroll viewport (or root viewport).
    pub fn activeViewportY(self: *const Context) struct { top: f32, bottom: f32 } {
        var top: f32 = self.root_rect.top;
        var bottom: f32 = self.root_rect.bottom;
        var idx = self.stack_len;
        while (idx > 0) {
            idx -= 1;
            const container = &self.stack[idx];
            if (container.is_scroll) {
                top = @max(top, container.bounds.top);
                bottom = @min(bottom, container.bounds.bottom);
            }
        }
        return .{ .top = top, .bottom = bottom };
    }

    /// Returns the vertical `y` position where the next layout item in the current container will start.
    pub fn nextCursorY(self: *const Context) f32 {
        const top = &self.stack[self.stack_len - 1];
        const gap = if (top.item_count > 0 and top.direction == .column) top.gap else 0.0;
        return top.cursor_y + gap;
    }

    /// Computes the visible index slice `[first, end)` and top/bottom `spacer` heights for a uniform
    /// vertical list of `item_count` rows with step `item_step_y` inside the active scroll viewport.
    /// Automatically latches the computed range across `Pass.input` and `Pass.paint` to preserve
    /// strict two-phase layout rect-count determinism even if scroll state is clamped at end-of-pass.
    pub fn computeVirtualRange(
        self: *Context,
        item_count: usize,
        item_step_y: f32,
        overscan: usize,
    ) VirtualRange {
        if (item_count == 0 or item_step_y <= 0.0) {
            return .{ .first = 0, .end = 0, .top_spacer_h = 0.0, .bottom_spacer_h = 0.0 };
        }
        const vp = self.activeViewportY();
        const list_start_y = self.nextCursorY();
        const rel_top = vp.top - list_start_y;
        const rel_bottom = vp.bottom - list_start_y;

        const raw_first: usize = if (rel_top > 0.0)
            @min(item_count, @as(usize, @intFromFloat(@floor(rel_top / item_step_y))))
        else
            0;
        var first: usize = raw_first -| overscan;

        const raw_end: usize = if (rel_bottom > 0.0)
            @min(item_count, @as(usize, @intFromFloat(@ceil(rel_bottom / item_step_y))))
        else
            0;
        var end: usize = @min(item_count, @max(first, raw_end + overscan));
        if (first == end) {
            if (first > 0) {
                first -= 1;
            } else {
                end = 1;
            }
        }

        const container_gap: f32 = if (self.stack_len > 0 and self.stack[self.stack_len - 1].direction == .column)
            self.stack[self.stack_len - 1].gap
        else
            0.0;

        const top_spacer_h: f32 = if (first > 0)
            @max(0.0, @as(f32, @floatFromInt(first)) * item_step_y - container_gap)
        else
            0.0;
        const rem_count: usize = item_count - end;
        const bottom_spacer_h: f32 = if (rem_count > 0)
            @max(0.0, @as(f32, @floatFromInt(rem_count)) * item_step_y - container_gap)
        else
            0.0;

        const latched_first = self.latch(usize, first);
        const latched_end = self.latch(usize, end);
        const latched_top = self.latch(f32, top_spacer_h);
        const latched_bottom = self.latch(f32, bottom_spacer_h);
        const safe_end = @min(item_count, latched_end);
        const safe_first = @min(safe_end, latched_first);

        return .{
            .first = safe_first,
            .end = safe_end,
            .top_spacer_h = latched_top,
            .bottom_spacer_h = latched_bottom,
        };
    }

    pub fn fmt(self: *Context, comptime format: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(self.arena, format, args) catch "";
    }

    fn drawBoxBorder(self: *Context, rect: c.sk_rect_t, style: BoxStyle) void {
        if (style.border_width <= 0 or style.border_color == Color.transparent or !style.border_edges.isAny()) return;
        const p = self.painter();
        if (style.border_edges.isAll()) {
            p.strokeRect(rect, style.border_color, style.border_width, style.corner_radius);
            return;
        }
        const bw = style.border_width;
        if (style.border_edges.top) {
            p.fillRect(Rect.xywh(rect.left, rect.top, rect.right - rect.left, bw), style.border_color, 0);
        }
        if (style.border_edges.bottom) {
            p.fillRect(Rect.xywh(rect.left, rect.bottom - bw, rect.right - rect.left, bw), style.border_color, 0);
        }
        if (style.border_edges.left) {
            p.fillRect(Rect.xywh(rect.left, rect.top, bw, rect.bottom - rect.top), style.border_color, 0);
        }
        if (style.border_edges.right) {
            p.fillRect(Rect.xywh(rect.right - bw, rect.top, bw, rect.bottom - rect.top), style.border_color, 0);
        }
    }

    fn emitSingleEdgeNativeBorders(self: *Context, base_wid: u64, rect: c.sk_rect_t, style: BoxStyle) void {
        if (style.border_width <= 0 or style.border_color == Color.transparent or style.border_edges.isAll() or !style.border_edges.isAny()) return;
        const bw = style.border_width;
        const clip = self.activeClipRect();
        const z: u32 = if (self.in_overlay) 2 else 1;
        const vhash = reconciler_mod.hashValueFields(.{ style.border_color, style.border_width, style.border_edges });
        if (style.border_edges.top) {
            self.emitNativeWidget(.{
                .wid = base_wid ^ 0xED6E_0001,
                .kind = .divider,
                .flags = .{ .in_overlay = self.in_overlay },
                .bounds = Rect.xywh(rect.left, rect.top, rect.right - rect.left, bw),
                .clip_rect = clip,
                .bg_color = style.border_color,
                .z_order = z,
                .visual_hash = vhash,
            });
        }
        if (style.border_edges.bottom) {
            self.emitNativeWidget(.{
                .wid = base_wid ^ 0xED6E_0002,
                .kind = .divider,
                .flags = .{ .in_overlay = self.in_overlay },
                .bounds = Rect.xywh(rect.left, rect.bottom - bw, rect.right - rect.left, bw),
                .clip_rect = clip,
                .bg_color = style.border_color,
                .z_order = z,
                .visual_hash = vhash,
            });
        }
        if (style.border_edges.left) {
            self.emitNativeWidget(.{
                .wid = base_wid ^ 0xED6E_0003,
                .kind = .divider,
                .flags = .{ .in_overlay = self.in_overlay },
                .bounds = Rect.xywh(rect.left, rect.top, bw, rect.bottom - rect.top),
                .clip_rect = clip,
                .bg_color = style.border_color,
                .z_order = z,
                .visual_hash = vhash,
            });
        }
        if (style.border_edges.right) {
            self.emitNativeWidget(.{
                .wid = base_wid ^ 0xED6E_0004,
                .kind = .divider,
                .flags = .{ .in_overlay = self.in_overlay },
                .bounds = Rect.xywh(rect.right - bw, rect.top, bw, rect.bottom - rect.top),
                .clip_rect = clip,
                .bg_color = style.border_color,
                .z_order = z,
                .visual_hash = vhash,
            });
        }
    }

    pub fn pushContainer(self: *Context, rect: c.sk_rect_t, style: BoxStyle) void {
        const has_visual = (style.bg_color != Color.transparent or style.border_width > 0 or style.is_sidebar);
        const panel_wid = if (has_visual) self.structuralAutoWid(0xC047_A14E) else 0;
        const panel_hash = if (has_visual) reconciler_mod.hashValueFields(.{
            style.bg_color,
            style.border_color,
            style.border_width,
            style.border_edges,
            style.corner_radius,
            style.is_sidebar,
        }) else 0;
        if (self.pass == .input and self.reconciler != null and has_visual) {
            self.recordReconcilerWidget(panel_wid, rect, panel_hash);
        }
        const native_surface = has_visual and self.useNativeForSurface(rect);
        if (native_surface and self.pass == .input) {
            self.emitNativeWidget(.{
                .wid = panel_wid,
                .kind = .panel,
                .flags = .{ .in_overlay = self.in_overlay, .is_sidebar = style.is_sidebar },
                .bounds = rect,
                .clip_rect = self.activeClipRect(),
                .corner_radius = style.corner_radius,
                .border_width = if (style.border_edges.isAll()) style.border_width else 0.0,
                .bg_color = style.bg_color,
                .border_color = style.border_color,
                .z_order = if (self.in_overlay) 1 else 0,
                .visual_hash = panel_hash,
            });
            self.emitSingleEdgeNativeBorders(panel_wid, rect, style);
        }
        if (!native_surface and self.shouldPaint(rect)) {
            if (style.bg_color != Color.transparent) {
                self.painter().fillRect(rect, style.bg_color, style.corner_radius);
            }

            self.drawBoxBorder(rect, style);
        }

        const content = c.sk_rect_t{
            .left = rect.left + style.padding.left,
            .top = rect.top + style.padding.top,
            .right = @max(rect.left + style.padding.left, rect.right - style.padding.right),
            .bottom = @max(rect.top + style.padding.top, rect.bottom - style.padding.bottom),
        };

        std.debug.assert(self.stack_len < self.stack.len);
        self.stack[self.stack_len] = .{
            .bounds = rect,
            .content_bounds = content,
            .cursor_x = content.left,
            .cursor_y = content.top,
            .max_child_right = content.left,
            .max_child_bottom = content.top,
            .direction = style.direction,
            .gap = style.gap,
            .item_count = 0,
            .style = style,
        };
        self.stack_len += 1;
    }

    pub fn beginBox(self: *Context, width: f32, height: f32, style: BoxStyle) c.sk_rect_t {
        const rect = self.nextRect(width, height);
        self.pushContainer(rect, style);
        if (style.direction == .row_wrap and height <= 0) {
            self.stack[self.stack_len - 1].auto_height = true;
        }
        return rect;
    }

    pub fn endBox(self: *Context) void {
        if (self.stack_len > 1) {
            const child = self.stack[self.stack_len - 1];
            self.stack_len -= 1;
            const parent = &self.stack[self.stack_len - 1];
            const child_content_bottom = if (child.direction == .row_wrap)
                @max(child.max_child_bottom, child.cursor_y + child.row_line_max_h) + child.style.padding.bottom
            else
                child.max_child_bottom + child.style.padding.bottom;
            const effective_bottom = if (child.auto_height)
                child_content_bottom
            else
                @max(child.bounds.bottom, child_content_bottom);
            parent.max_child_right = @max(parent.max_child_right, @max(child.bounds.right, child.max_child_right + child.style.padding.right));
            parent.max_child_bottom = @max(parent.max_child_bottom, effective_bottom);
            if (parent.direction == .column and (child.auto_height or effective_bottom > child.bounds.bottom)) {
                parent.cursor_y = effective_bottom;
            } else if (parent.direction == .row_wrap) {
                parent.row_line_max_h = @max(parent.row_line_max_h, effective_bottom - child.bounds.top);
            }
        }
    }

    // ========================================================================
    // Scrollable Container (`beginScrollBox` / `endScrollBox`)
    // ========================================================================

    /// Returns the content-relative vertical scroll offset (`scroll_y`) that aligns `rect_top`
    /// with the top of the nearest enclosing scrollable container's content area.
    pub fn scrollOffsetForRectTop(self: *const Context, rect_top: f32) f32 {
        var i: usize = self.stack_len;
        while (i > 0) {
            i -= 1;
            const c_item = self.stack[i];
            if (c_item.is_scroll) {
                if (c_item.scroll_state) |ss| {
                    const unpainted_top = c_item.content_bounds.top - ss.scroll_y;
                    return @max(0.0, rect_top - unpainted_top);
                }
            }
        }
        return 0.0;
    }

    /// Begins a 2D (vertically and horizontally) scrollable container box with hardware scissor
    /// clipping, trackpad/mouse-wheel scrolling (`scroll_dx` / `scroll_dy`), and interactive
    /// draggable vertical and horizontal scrollbar thumbs.
    /// Scroll offsets and content dimensions are automatically persisted via `useState`.
    pub fn beginScrollBox(
        self: *Context,
        scroll_id_str: []const u8,
        width: f32,
        height: f32,
        style: BoxStyle,
    ) c.sk_rect_t {
        const scroll_state: *ScrollState = if (self.platform_ctx != null)
            self.useState(ScrollState, scroll_id_str, .{})
        else
            &self.fallback_scroll_state;
        return self.beginScrollBoxWithState(scroll_id_str, scroll_state, width, height, style);
    }

    /// Begins a 2D scrollable container box backed by an explicit caller-owned `scroll_state`
    /// (for example, per-buffer `ScrollState` stored inside `CodeEditorBuffer`).
    pub fn beginScrollBoxWithState(
        self: *Context,
        scroll_id_str: []const u8,
        scroll_state: *ScrollState,
        width: f32,
        height: f32,
        style: BoxStyle,
    ) c.sk_rect_t {
        const rect = self.nextRect(width, height);
        const scroll_wid = self.resolveIdAndLabel(scroll_id_str).wid;

        const raw_viewport_w = @max(1.0, (rect.right - rect.left) - style.padding.left - style.padding.right);
        const raw_viewport_h = @max(1.0, (rect.bottom - rect.top) - style.padding.top - style.padding.bottom);
        const compact_strip = (rect.bottom - rect.top) <= 40.0;
        const allow_h_scroll = style.allow_h_scroll;

        const raw_v_scrollbar_gutter: f32 = if (style.show_v_scrollbar and !compact_strip and scroll_state.content_height > raw_viewport_h + 0.5) 8.0 else 0.0;
        const raw_h_scrollbar_gutter: f32 = if (allow_h_scroll and !compact_strip and scroll_state.content_width > raw_viewport_w + 0.5) 8.0 else 0.0;
        const v_scrollbar_gutter = self.latch(f32, raw_v_scrollbar_gutter);
        const h_scrollbar_gutter = self.latch(f32, raw_h_scrollbar_gutter);

        const viewport_w = @max(1.0, raw_viewport_w - v_scrollbar_gutter);
        const viewport_h = @max(1.0, raw_viewport_h - h_scrollbar_gutter);
        scroll_state.viewport_width = viewport_w;
        scroll_state.viewport_height = viewport_h;
        const max_scroll_x = if (allow_h_scroll) @max(0.0, scroll_state.content_width - viewport_w) else 0.0;
        const max_scroll_y = @max(0.0, scroll_state.content_height - viewport_h);

        // Handle mouse-wheel / trackpad 2D scrolling during the `.input` pass when hovered
        if (self.pass == .input) {
            const clamped_initial_x = std.math.clamp(scroll_state.scroll_x, 0.0, max_scroll_x);
            if (clamped_initial_x != scroll_state.scroll_x) {
                scroll_state.scroll_x = clamped_initial_x;
                self.markDirty(rect);
            }

            const clamped_initial_y = std.math.clamp(scroll_state.scroll_y, 0.0, max_scroll_y);
            if (clamped_initial_y != scroll_state.scroll_y) {
                scroll_state.scroll_y = clamped_initial_y;
                self.markDirty(rect);
            }

            if (self.isHovered(rect)) {
                const snapped = scroll_state.snapDelta(self.scroll_dx, self.scroll_dy);
                if (snapped.dx != 0 and max_scroll_x > 0) {
                    const next_scroll_x = std.math.clamp(scroll_state.scroll_x - snapped.dx, 0.0, max_scroll_x);
                    if (next_scroll_x != scroll_state.scroll_x) {
                        scroll_state.scroll_x = next_scroll_x;
                        self.markDirty(rect);
                        self.settle_requested = true;
                    }
                } else if (snapped.dy != 0 and (max_scroll_y == 0 or self.mouse_shift) and max_scroll_x > 0) {
                    // If container only overflows horizontally or Shift is held, vertical wheel pans horizontally
                    const next_scroll_x = std.math.clamp(scroll_state.scroll_x - snapped.dy, 0.0, max_scroll_x);
                    if (next_scroll_x != scroll_state.scroll_x) {
                        scroll_state.scroll_x = next_scroll_x;
                        self.markDirty(rect);
                        self.settle_requested = true;
                    }
                }

                if (!self.mouse_shift and snapped.dy != 0 and max_scroll_y > 0) {
                    const next_scroll_y = std.math.clamp(scroll_state.scroll_y - snapped.dy, 0.0, max_scroll_y);
                    if (next_scroll_y != scroll_state.scroll_y) {
                        scroll_state.scroll_y = next_scroll_y;
                        self.markDirty(rect);
                        self.settle_requested = true;
                    }
                }
            } else {
                scroll_state.decayAxisBias();
            }
        }

        // Draw panel background before clipping child content
        const native_surface = self.useNativeForSurface(rect);
        if (native_surface and self.pass == .input and (style.bg_color != Color.transparent or style.border_width > 0 or style.is_sidebar)) {
            const scroll_panel_wid = scroll_wid ^ 0x5C80_B078;
            self.emitNativeWidget(.{
                .wid = scroll_panel_wid,
                .kind = .panel,
                .flags = .{ .in_overlay = self.in_overlay, .is_sidebar = style.is_sidebar },
                .bounds = rect,
                .clip_rect = self.activeClipRect(),
                .corner_radius = style.corner_radius,
                .border_width = if (style.border_edges.isAll()) style.border_width else 0.0,
                .bg_color = style.bg_color,
                .border_color = style.border_color,
                .z_order = if (self.in_overlay) 1 else 0,
                .visual_hash = reconciler_mod.hashValueFields(.{ style.bg_color, style.border_color, style.border_width, style.border_edges, style.corner_radius, style.is_sidebar }),
            });
            self.emitSingleEdgeNativeBorders(scroll_panel_wid, rect, style);
        }
        if (!native_surface and self.shouldPaint(rect) and style.bg_color != Color.transparent) {
            self.painter().fillRect(rect, style.bg_color, style.corner_radius);
        }

        var save_count: i32 = 0;
        if (self.pass == .paint) {
            const inset = style.border_width;
            const clip_r = c.sk_rect_t{
                .left = rect.left + inset,
                .top = rect.top + inset,
                .right = rect.right - inset,
                .bottom = rect.bottom - inset,
            };
            if (self.custom_painter != null or self.has_canvas) {
                const p = self.painter();
                save_count = p.save();
                p.clipRect(clip_r);
            }
        }

        const content = c.sk_rect_t{
            .left = rect.left + style.padding.left,
            .top = rect.top + style.padding.top,
            .right = @max(rect.left + style.padding.left, rect.right - style.padding.right - v_scrollbar_gutter),
            .bottom = @max(rect.top + style.padding.top, rect.bottom - style.padding.bottom - h_scrollbar_gutter),
        };

        const eff_scroll_x = self.latch(f32, scroll_state.scroll_x);
        const eff_scroll_y = self.latch(f32, scroll_state.scroll_y);
        const start_x = content.left - eff_scroll_x;
        const start_y = content.top - eff_scroll_y;

        std.debug.assert(self.stack_len < self.stack.len);
        self.stack[self.stack_len] = .{
            .bounds = rect,
            .content_bounds = content,
            .cursor_x = start_x,
            .cursor_y = start_y,
            .max_child_right = start_x,
            .max_child_bottom = start_y,
            .direction = style.direction,
            .gap = style.gap,
            .item_count = 0,
            .is_scroll = true,
            .style = style,
            .scroll_id = scroll_wid,
            .scroll_state = scroll_state,
            .scroll_origin_x = start_x,
            .scroll_origin_y = start_y,
            .canvas_save_count = save_count,
        };
        self.stack_len += 1;
        return rect;
    }

    /// Completes a scrollable container, updates its measured content width & height, processes
    /// vertical & horizontal scrollbar thumb dragging, and renders the scrollbar overlays + border.
    pub fn endScrollBox(self: *Context) void {
        if (self.stack_len <= 1) return;
        const container = self.stack[self.stack_len - 1];
        self.stack_len -= 1;

        if (!container.is_scroll) return;
        const scroll_state = container.scroll_state orelse return;
        const rect = container.bounds;
        const content = container.content_bounds;
        const style = container.style;

        // Compute total horizontal width & vertical height of all children laid out inside the scroll box
        const prev_w = scroll_state.content_width;
        const prev_h = scroll_state.content_height;
        const allow_h_scroll = style.allow_h_scroll;

        const unpainted_left = container.scroll_origin_x;
        const viewport_w = @max(1.0, content.right - content.left);
        const measured_w = if (allow_h_scroll)
            @max(0.0, @max(container.cursor_x, container.max_child_right) - unpainted_left)
        else
            viewport_w;

        const unpainted_top = container.scroll_origin_y;
        const content_bottom = if (container.direction == .row_wrap)
            @max(container.max_child_bottom, container.cursor_y + container.row_line_max_h) + style.padding.bottom
        else
            @max(container.cursor_y, container.max_child_bottom);
        const measured_h = @max(0.0, content_bottom - unpainted_top);
        const viewport_h = @max(1.0, content.bottom - content.top);

        const max_scroll_x = if (allow_h_scroll) @max(0.0, measured_w - viewport_w) else 0.0;
        const max_scroll_y = @max(0.0, measured_h - viewport_h);

        const raw_vp_w = @max(1.0, (rect.right - rect.left) - style.padding.left - style.padding.right);
        const raw_vp_h = @max(1.0, (rect.bottom - rect.top) - style.padding.top - style.padding.bottom);
        const compact_strip_sb = (rect.bottom - rect.top) <= 40.0;
        const prev_has_v_sb = style.show_v_scrollbar and !compact_strip_sb and (prev_h > raw_vp_h + 0.5);
        const prev_has_h_sb = allow_h_scroll and !compact_strip_sb and (prev_w > raw_vp_w + 0.5);
        const next_has_v_sb = style.show_v_scrollbar and !compact_strip_sb and (measured_h > raw_vp_h + 0.5);
        const next_has_h_sb = allow_h_scroll and !compact_strip_sb and (measured_w > raw_vp_w + 0.5);

        if (self.pass == .input) {
            scroll_state.content_width = measured_w;
            scroll_state.viewport_width = viewport_w;
            scroll_state.content_height = measured_h;
            scroll_state.viewport_height = viewport_h;

            if (@abs(measured_w - prev_w) > 0.5 or @abs(measured_h - prev_h) > 0.5) {
                self.markDirty(rect);
            }
            if (prev_has_v_sb != next_has_v_sb or prev_has_h_sb != next_has_h_sb) {
                self.settle_requested = true;
            }

            if (scroll_state.scroll_x > max_scroll_x) {
                scroll_state.scroll_x = max_scroll_x;
                self.markDirty(rect);
                if (self.reconciler != null) {
                    self.settle_requested = true;
                } else {
                    self.animating_this_frame = true;
                }
            }

            if (scroll_state.scroll_y > max_scroll_y) {
                scroll_state.scroll_y = max_scroll_y;
                self.markDirty(rect);
                if (self.reconciler != null) {
                    self.settle_requested = true;
                } else {
                    self.animating_this_frame = true;
                }
            }
        }

        const compact_strip = (rect.bottom - rect.top) <= 40.0;
        const has_v_scrollbar = style.show_v_scrollbar and !compact_strip and max_scroll_y > 0.5;
        const has_h_scrollbar = !compact_strip and max_scroll_x > 0.5;
        const track_margin: f32 = 8.0;
        const corner_reserve: f32 = if (has_v_scrollbar and has_h_scrollbar) 8.0 else 0.0;

        // 1. Vertical scrollbar track & thumb geometry
        const track_w: f32 = 5.0;
        const track_x = rect.right - track_w - 4.0;
        const track_top = rect.top + track_margin;
        const track_bottom = rect.bottom - track_margin - corner_reserve;
        const track_h = @max(16.0, track_bottom - track_top);

        const visible_ratio_y = std.math.clamp(viewport_h / @max(1.0, measured_h), 0.1, 1.0);
        const thumb_h = @max(24.0, track_h * visible_ratio_y);
        const scrollable_track_h = @max(1.0, track_h - thumb_h);
        const scroll_norm_y = if (max_scroll_y > 0) std.math.clamp(scroll_state.scroll_y / max_scroll_y, 0.0, 1.0) else 0.0;
        const thumb_y = track_top + scroll_norm_y * scrollable_track_h;

        const v_thumb_wid = container.scroll_id ^ 0x5C80_11BA;
        const thumb_touch_pad: f32 = if (self.isTouchMode()) 14.0 else 5.0;
        const v_thumb_hit_rect = Rect.xywh(track_x - thumb_touch_pad, track_top, track_w + thumb_touch_pad + 4.0, track_h);

        // 2. Horizontal scrollbar track & thumb geometry
        const h_track_h: f32 = 5.0;
        const h_track_y = rect.bottom - h_track_h - 4.0;
        const h_track_left = rect.left + track_margin;
        const h_track_right = rect.right - track_margin - corner_reserve;
        const h_track_w = @max(16.0, h_track_right - h_track_left);

        const visible_ratio_x = std.math.clamp(viewport_w / @max(1.0, measured_w), 0.1, 1.0);
        const thumb_w = @max(24.0, h_track_w * visible_ratio_x);
        const scrollable_track_w = @max(1.0, h_track_w - thumb_w);
        const scroll_norm_x = if (max_scroll_x > 0) std.math.clamp(scroll_state.scroll_x / max_scroll_x, 0.0, 1.0) else 0.0;
        const thumb_x = h_track_left + scroll_norm_x * scrollable_track_w;

        const h_thumb_wid = container.scroll_id ^ 0x4853_C801;
        const h_thumb_hit_rect = Rect.xywh(h_track_left, h_track_y - thumb_touch_pad, h_track_w, h_track_h + thumb_touch_pad + 4.0);

        if (self.pass == .input) {
            if (has_v_scrollbar) {
                const hovered = self.isHovered(v_thumb_hit_rect);
                if (hovered) {
                    self.hot_id = v_thumb_wid;
                    if (self.mouse_pressed) {
                        self.active_id = v_thumb_wid;
                        if (self.mouse_y >= thumb_y and self.mouse_y <= thumb_y + thumb_h) {
                            scroll_state.drag_grab_offset = self.mouse_y - thumb_y;
                        } else {
                            scroll_state.drag_grab_offset = thumb_h * 0.5;
                        }
                    }
                }

                const hover_changed = (hovered and self.prev_hot_id != v_thumb_wid) or (!hovered and self.prev_hot_id == v_thumb_wid);
                const active_changed = (self.active_id == v_thumb_wid and self.mouse_pressed) or
                    (self.prev_active_id == v_thumb_wid and self.mouse_released);
                if (hover_changed or active_changed) {
                    self.markDirty(v_thumb_hit_rect);
                }

                if (self.active_id == v_thumb_wid and self.mouse_down) {
                    const target_thumb_top = self.mouse_y - scroll_state.drag_grab_offset;
                    const drag_norm = std.math.clamp((target_thumb_top - track_top) / scrollable_track_h, 0.0, 1.0);
                    const new_scroll = drag_norm * max_scroll_y;
                    if (new_scroll != scroll_state.scroll_y) {
                        scroll_state.scroll_y = new_scroll;
                        self.markDirty(rect);
                        if (self.reconciler != null) {
                            self.settle_requested = true;
                        } else {
                            self.animating_this_frame = true;
                        }
                    }
                }
            }

            if (has_h_scrollbar) {
                const hovered_h = self.isHovered(h_thumb_hit_rect);
                if (hovered_h) {
                    self.hot_id = h_thumb_wid;
                    if (self.mouse_pressed) {
                        self.active_id = h_thumb_wid;
                        if (self.mouse_x >= thumb_x and self.mouse_x <= thumb_x + thumb_w) {
                            scroll_state.drag_grab_offset_x = self.mouse_x - thumb_x;
                        } else {
                            scroll_state.drag_grab_offset_x = thumb_w * 0.5;
                        }
                    }
                }

                const hover_changed_h = (hovered_h and self.prev_hot_id != h_thumb_wid) or (!hovered_h and self.prev_hot_id == h_thumb_wid);
                const active_changed_h = (self.active_id == h_thumb_wid and self.mouse_pressed) or
                    (self.prev_active_id == h_thumb_wid and self.mouse_released);
                if (hover_changed_h or active_changed_h) {
                    self.markDirty(h_thumb_hit_rect);
                }

                if (self.active_id == h_thumb_wid and self.mouse_down) {
                    const target_thumb_left = self.mouse_x - scroll_state.drag_grab_offset_x;
                    const drag_norm_x = std.math.clamp((target_thumb_left - h_track_left) / scrollable_track_w, 0.0, 1.0);
                    const new_scroll_x = drag_norm_x * max_scroll_x;
                    if (new_scroll_x != scroll_state.scroll_x) {
                        scroll_state.scroll_x = new_scroll_x;
                        self.markDirty(rect);
                        if (self.reconciler != null) {
                            self.settle_requested = true;
                        } else {
                            self.animating_this_frame = true;
                        }
                    }
                }
            }

            if (self.useNativeForSurface(rect)) {
                if (has_v_scrollbar) {
                    const eff_norm_y = if (max_scroll_y > 0) std.math.clamp(scroll_state.scroll_y / max_scroll_y, 0.0, 1.0) else 0.0;
                    const eff_thumb_y = track_top + eff_norm_y * scrollable_track_h;
                    const is_dragging_v = (self.active_id == v_thumb_wid and self.mouse_down);
                    const is_hovered_v = (self.hot_id == v_thumb_wid);
                    const thumb_color_v = if (is_dragging_v)
                        self.theme.accent
                    else if (is_hovered_v)
                        self.theme.accent_hover
                    else
                        Color.argb(145, 148, 163, 184);
                    self.emitNativeWidget(.{
                        .wid = v_thumb_wid,
                        .kind = .panel,
                        .flags = .{ .in_overlay = self.in_overlay },
                        .bounds = Rect.xywh(track_x, eff_thumb_y, track_w, thumb_h),
                        .clip_rect = rect,
                        .corner_radius = 2.5,
                        .bg_color = thumb_color_v,
                        .z_order = if (self.in_overlay) 2 else 1,
                        .visual_hash = reconciler_mod.hashValueFields(.{ eff_thumb_y, thumb_h, thumb_color_v }),
                    });
                }
                if (has_h_scrollbar) {
                    const eff_norm_x = if (max_scroll_x > 0) std.math.clamp(scroll_state.scroll_x / max_scroll_x, 0.0, 1.0) else 0.0;
                    const eff_thumb_x = h_track_left + eff_norm_x * scrollable_track_w;
                    const is_dragging_h = (self.active_id == h_thumb_wid and self.mouse_down);
                    const is_hovered_h = (self.hot_id == h_thumb_wid);
                    const thumb_color_h = if (is_dragging_h)
                        self.theme.accent
                    else if (is_hovered_h)
                        self.theme.accent_hover
                    else
                        Color.argb(145, 148, 163, 184);
                    self.emitNativeWidget(.{
                        .wid = h_thumb_wid,
                        .kind = .panel,
                        .flags = .{ .in_overlay = self.in_overlay },
                        .bounds = Rect.xywh(eff_thumb_x, h_track_y, thumb_w, h_track_h),
                        .clip_rect = rect,
                        .corner_radius = 2.5,
                        .bg_color = thumb_color_h,
                        .z_order = if (self.in_overlay) 2 else 1,
                        .visual_hash = reconciler_mod.hashValueFields(.{ eff_thumb_x, thumb_w, thumb_color_h }),
                    });
                }
            }

            self.recordReconcilerWidget(
                container.scroll_id ^ 0x5C80_B077,
                rect,
                reconciler_mod.hashValueFields(.{
                    style.bg_color,
                    style.border_color,
                    style.border_width,
                    style.border_edges,
                    style.corner_radius,
                    has_v_scrollbar,
                    has_h_scrollbar,
                    scroll_state.scroll_x,
                    scroll_state.scroll_y,
                    measured_w,
                    measured_h,
                    self.hot_id == v_thumb_wid,
                    self.active_id == v_thumb_wid and self.mouse_down,
                    self.hot_id == h_thumb_wid,
                    self.active_id == h_thumb_wid and self.mouse_down,
                }),
            );
        }

        if (self.pass == .paint) {
            if (self.custom_painter != null or self.has_canvas) {
                self.painter().restoreToCount(container.canvas_save_count);
            }

            if (!self.useNativeForSurface(rect) and self.shouldPaint(rect)) {
                const p = self.painter();
                // Draw vertical scrollbar track & thumb
                if (has_v_scrollbar) {
                    p.fillRect(Rect.xywh(track_x, track_top, track_w, track_h), Color.argb(60, 15, 23, 42), 2.5);

                    const is_dragging = (self.active_id == v_thumb_wid and self.mouse_down);
                    const is_hovered = (self.hot_id == v_thumb_wid);
                    const thumb_color = if (is_dragging)
                        self.theme.accent
                    else if (is_hovered)
                        self.theme.accent_hover
                    else
                        Color.argb(145, 148, 163, 184);

                    p.fillRect(Rect.xywh(track_x, thumb_y, track_w, thumb_h), thumb_color, 2.5);
                }

                // Draw horizontal scrollbar track & thumb
                if (has_h_scrollbar) {
                    p.fillRect(Rect.xywh(h_track_left, h_track_y, h_track_w, h_track_h), Color.argb(60, 15, 23, 42), 2.5);

                    const is_dragging_h = (self.active_id == h_thumb_wid and self.mouse_down);
                    const is_hovered_h = (self.hot_id == h_thumb_wid);
                    const thumb_color_h = if (is_dragging_h)
                        self.theme.accent
                    else if (is_hovered_h)
                        self.theme.accent_hover
                    else
                        Color.argb(145, 148, 163, 184);

                    p.fillRect(Rect.xywh(thumb_x, h_track_y, thumb_w, h_track_h), thumb_color_h, 2.5);
                }

                // Draw container border on top of clipped content
                self.drawBoxBorder(rect, style);
            }
        }
    }

    pub fn availableWidth(self: *const Context) f32 {
        const top = &self.stack[self.stack_len - 1];
        return switch (top.direction) {
            .column => top.content_bounds.right - top.content_bounds.left,
            .row, .row_wrap => blk: {
                const gap = if (top.item_count > 0) top.gap else 0.0;
                break :blk @max(0, top.content_bounds.right - top.cursor_x - gap);
            },
        };
    }

    pub fn availableHeight(self: *const Context) f32 {
        const top = &self.stack[self.stack_len - 1];
        return switch (top.direction) {
            .column => blk: {
                const gap = if (top.item_count > 0) top.gap else 0.0;
                break :blk @max(0, top.content_bounds.bottom - top.cursor_y - gap);
            },
            .row, .row_wrap => top.content_bounds.bottom - top.content_bounds.top,
        };
    }

    pub fn resolveWidth(self: *const Context, w: Size) f32 {
        const top = &self.stack[self.stack_len - 1];
        const parent_total = top.content_bounds.right - top.content_bounds.left;
        return w.resolve(self.availableWidth(), parent_total, top.gap);
    }

    pub fn resolveHeight(self: *const Context, h: Size) f32 {
        const top = &self.stack[self.stack_len - 1];
        const parent_total = top.content_bounds.bottom - top.content_bounds.top;
        return h.resolve(self.availableHeight(), parent_total, top.gap);
    }

    pub fn resolveSize(self: *const Context, s: Size, is_width: bool) f32 {
        return if (is_width) self.resolveWidth(s) else self.resolveHeight(s);
    }

    /// Returns a `.pixels(...)` height that fills the remaining space in the current column
    /// after reserving `reserve_px` for sibling sections below, clamped to at least `min_px`.
    pub fn remainingHeight(self: *const Context, reserve_px: f32, min_px: f32) Size {
        return .pixels(@max(min_px, self.availableHeight() - reserve_px));
    }

    /// Returns a `.pixels(...)` width that fills the remaining space in the current row
    /// after reserving `reserve_px` for trailing siblings, clamped to at least `min_px`.
    pub fn remainingWidth(self: *const Context, reserve_px: f32, min_px: f32) Size {
        return .pixels(@max(min_px, self.availableWidth() - reserve_px));
    }

    // ========================================================================
    // Declarative Container Guards (`box`, `row`, `column`, `flowWrap`, `scrollPanel`)
    // ========================================================================

    pub fn box(self: *Context, cfg: ContainerConfig) BoxGuard {
        const dir = cfg.direction orelse .column;
        const style = cfg.toBoxStyle(dir, self.theme);
        const w = self.resolveWidth(cfg.w);
        const h = if (dir == .row_wrap and cfg.h != .px) 0.0 else self.resolveHeight(cfg.h);
        const rect = self.beginBox(w, h, style);
        return .{ .ctx = self, .rect = rect };
    }

    pub fn row(self: *Context, cfg: ContainerConfig) BoxGuard {
        var r_cfg = cfg;
        if (r_cfg.direction == null) r_cfg.direction = .row;
        return self.box(r_cfg);
    }

    pub fn column(self: *Context, cfg: ContainerConfig) BoxGuard {
        var c_cfg = cfg;
        if (c_cfg.direction == null) c_cfg.direction = .column;
        return self.box(c_cfg);
    }

    pub fn flowWrap(self: *Context, cfg: ContainerConfig) ScopedContainer {
        var fw_cfg = cfg;
        if (fw_cfg.direction == null) fw_cfg.direction = .row_wrap;
        return self.box(fw_cfg);
    }

    pub fn scrollPanel(self: *Context, scroll_id_str: []const u8, cfg: ContainerConfig) ScrollGuard {
        const dir = cfg.direction orelse .column;
        const style = cfg.toBoxStyle(dir, self.theme);
        const w = self.resolveWidth(cfg.w);
        const h = self.resolveHeight(cfg.h);
        const rect = self.beginScrollBox(scroll_id_str, w, h, style);
        return .{ .ctx = self, .rect = rect };
    }

    /// Registers (or clears) a floating overlay rectangle so background widgets underneath it
    /// do not receive hover/click events during `.input`.
    pub fn setBlockingOverlay(self: *Context, rect: ?c.sk_rect_t) void {
        if (rect) |r| {
            if (self.blocking_overlay_count < self.blocking_overlay_rects.len) {
                self.blocking_overlay_rects[self.blocking_overlay_count] = r;
                self.blocking_overlay_count += 1;
            }
            self.blocking_overlay_rect = if (self.blocking_overlay_rect) |existing|
                Rect.unionRect(existing, r)
            else
                r;
        } else {
            self.blocking_overlay_rect = null;
            self.blocking_overlay_count = 0;
        }
    }

    /// Returns `true` when `(x, y)` is inside any active blocking or retained overlay rectangle
    /// while the caller is outside an `overlayBox`.
    pub fn isBlockedByOverlay(self: *const Context, x: f32, y: f32) bool {
        return overlays_mod.isBlockedByOverlay(self, x, y);
    }

    /// Returns `true` during `Pass.input` when a mouse press occurred outside all of the provided `rects`.
    /// Useful for dismissing open popovers, dropdown menus, or flyouts.
    pub fn clickedOutside(self: *const Context, rects: []const c.sk_rect_t) bool {
        if (self.pass != .input or !self.mouse_pressed) return false;
        for (rects) |r| {
            if (self.mouse_x >= r.left and self.mouse_x <= r.right and
                self.mouse_y >= r.top and self.mouse_y <= r.bottom)
            {
                return false;
            }
        }
        return true;
    }

    /// Begins a floating overlay container at `rect` on top of the current layout without
    /// shifting or affecting parent layout cursors.
    pub fn overlayBox(self: *Context, rect: c.sk_rect_t, cfg: ContainerConfig) OverlayGuard {
        self.in_overlay = true;
        self.overlay_box_seq +%= 1;
        if (self.pass == .input and self.frame_registered_overlay_count < self.frame_registered_overlays.len) {
            self.frame_registered_overlays[self.frame_registered_overlay_count] = rect;
            self.frame_registered_overlay_count += 1;
        }
        const dir = cfg.direction orelse .column;
        const style = cfg.toBoxStyle(dir, self.theme);

        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(
                self.structuralAutoWid(0x0AE8_1A70),
                Rect.outset(rect, 6.0, 6.0),
                reconciler_mod.hashValueFields(.{
                    style.bg_color,
                    style.border_color,
                    style.border_width,
                    style.border_edges,
                    style.corner_radius,
                }),
            );
        }

        if (!self.useNativeForSurface(rect) and self.shouldPaint(Rect.outset(rect, 6.0, 6.0))) {
            self.paint.setStyle(.fill);
            self.paint.setColor(Color.argb(85, 0, 0, 0));
            self.canvas.drawRoundRect(Rect.outset(rect, 4.0, 4.0), style.corner_radius + 3.0, style.corner_radius + 3.0, self.paint);
            self.paint.setColor(Color.argb(135, 0, 0, 0));
            self.canvas.drawRoundRect(Rect.outset(rect, 1.5, 1.5), style.corner_radius + 1.0, style.corner_radius + 1.0, self.paint);
        }

        self.pushContainer(rect, style);
        return .{ .ctx = self, .rect = rect };
    }

    /// Computes a centered floating modal rectangle anchored at `top_y` within `win_w`.
    pub fn topCenteredOverlayRect(
        win_w: f32,
        top_y: f32,
        min_w: f32,
        max_w: f32,
        width_ratio: f32,
        height: f32,
    ) c.sk_rect_t {
        const w = std.math.clamp(win_w * width_ratio, min_w, @min(max_w, @max(min_w, win_w - 32.0)));
        const x = @floor((win_w - w) * 0.5);
        return Rect.xywh(x, top_y, w, height);
    }

    /// Returns `true` during `Pass.input` if the user pressed the mouse below `min_y` and outside `overlay_rect`.
    pub fn isClickedOutsideOverlay(self: *const Context, overlay_rect: c.sk_rect_t, min_y: f32) bool {
        if (self.pass != .input or !self.mouse_pressed or self.mouse_y <= min_y) return false;
        return self.mouse_x < overlay_rect.left or self.mouse_x > overlay_rect.right or
            self.mouse_y < overlay_rect.top or self.mouse_y > overlay_rect.bottom;
    }

    /// Returns `true` during `Pass.input` when a right mouse press occurred inside `rect`.
    pub fn rightClicked(self: *Context, rect: c.sk_rect_t) bool {
        if (self.pass != .input or !self.right_mouse_pressed) return false;
        if (!self.isHovered(rect)) return false;
        self.markDirty(rect);
        return true;
    }

    fn contextMenuItemHeight(self: *const Context) f32 {
        return if (self.isTouchMode()) 34.0 else 25.0;
    }

    /// Computes a viewport-clamped floating context menu rectangle anchored near `(anchor_x, anchor_y)`.
    pub fn contextMenuRect(
        self: *const Context,
        anchor_x: f32,
        anchor_y: f32,
        width: f32,
        items: []const ContextMenuItem,
    ) c.sk_rect_t {
        const item_h = self.contextMenuItemHeight();
        var total_h: f32 = 8.0; // 4pt top + 4pt bottom padding
        for (items) |item| {
            total_h += if (item.separator) 7.0 else item_h;
        }
        const win_l = self.root_rect.left;
        const win_t = self.root_rect.top;
        const win_r = self.root_rect.right;
        const win_b = self.root_rect.bottom;
        const max_x = @max(win_l + 4.0, win_r - width - 6.0);
        const max_y = @max(win_t + 4.0, win_b - total_h - 6.0);
        const x = std.math.clamp(anchor_x, win_l + 4.0, max_x);
        const y = std.math.clamp(anchor_y, win_t + 4.0, max_y);
        return Rect.xywh(x, y, width, total_h);
    }

    /// Renders a single item or horizontal separator inside a `contextMenu` overlay container.
    pub fn contextMenuItem(self: *Context, item: ContextMenuItem) bool {
        if (item.separator) {
            const r = self.nextRect(0, 7.0);
            const native_surface = self.useNativeForSurface(r);
            if (native_surface and self.pass == .input) {
                const y = @floor((r.top + r.bottom) * 0.5);
                self.emitNativeWidget(.{
                    .wid = self.structuralAutoWid(0xC7E0_5E9A),
                    .kind = .divider,
                    .flags = .{ .in_overlay = self.in_overlay },
                    .bounds = Rect.xywh(r.left + 6.0, y, @max(1.0, (r.right - r.left) - 12.0), 1.0),
                    .clip_rect = self.activeClipRect(),
                    .bg_color = self.theme.border_subtle,
                    .z_order = if (self.in_overlay) 2 else 1,
                });
            } else if (!native_surface and self.shouldPaint(r)) {
                const y = @floor((r.top + r.bottom) * 0.5);
                self.paint.setStyle(.fill);
                self.paint.setColor(self.theme.border_subtle);
                self.canvas.drawRect(Rect.xywh(r.left + 6.0, y, @max(1.0, (r.right - r.left) - 12.0), 1.0), self.paint);
            }
            return false;
        }

        const row_h = self.contextMenuItemHeight();
        const resolved = self.resolveIdAndLabel(item.label);
        const r = self.nextRect(0, row_h);
        const native_surface = self.useNativeForSurface(r);
        const clicked = if (item.enabled) self.pollClickControl(resolved.wid, r, native_surface) else false;
        const hovered = item.enabled and (self.hot_id == resolved.wid);
        const vhash = reconciler_mod.hashValueFields(.{ resolved.display, item.shortcut, item.enabled, item.danger, hovered });

        if (native_surface and self.pass == .input) {
            const label_col = if (!item.enabled)
                Color.rgb(98, 102, 108)
            else if (item.danger)
                self.theme.danger
            else
                self.theme.text_primary;
            const bg_col = if (hovered)
                (if (item.danger) Color.withAlpha(self.theme.danger, 45) else self.theme.accent)
            else
                Color.transparent;
            self.emitNativeWidget((graphics.NativeWidgetDesc{
                .wid = resolved.wid,
                .kind = .button,
                .variant = @backingInt(graphics.NativeButtonVariant.tab),
                .font_role = .body,
                .font_size = self.font_sizes.body,
                .flags = .{
                    .enabled = item.enabled,
                    .selected = hovered,
                    .in_overlay = self.in_overlay,
                },
                .bounds = r,
                .clip_rect = self.activeClipRect(),
                .corner_radius = 4.5,
                .bg_color = bg_col,
                .fg_color = label_col,
                .border_color = if (!item.enabled) Color.rgb(78, 82, 88) else self.theme.text_muted,
                .z_order = if (self.in_overlay) 2 else 1,
                .visual_hash = vhash,
            }).withText(resolved.display).withAuxText(item.shortcut));
        }

        if (!native_surface and self.shouldPaint(r)) {
            if (hovered) {
                self.paint.setStyle(.fill);
                self.paint.setColor(if (item.danger) Color.withAlpha(self.theme.danger, 45) else self.theme.accent);
                self.canvas.drawRoundRect(r, 4.5, 4.5, self.paint);
            }

            const save_cnt = self.canvas.save();
            defer self.canvas.restoreToCount(save_cnt);
            self.canvas.clipRect(Rect.ltrb(r.left + 4.0, r.top, r.right - 4.0, r.bottom), .intersect, false);

            const by = r.top + row_h * 0.68;
            self.paint.setStyle(.fill);
            const label_col = if (!item.enabled)
                Color.rgb(98, 102, 108)
            else if (item.danger)
                (if (hovered) Color.rgb(255, 130, 130) else self.theme.danger)
            else if (hovered)
                Color.rgb(255, 255, 255)
            else
                self.theme.text_primary;

            self.paint.setColor(label_col);
            const sw = if (item.shortcut.len > 0) self.measureTextCached(self.font_mono, item.shortcut) else 0.0;
            const max_label_right = if (sw > 0.0) (r.right - sw - 18.0) else (r.right - 8.0);
            if (max_label_right > r.left + 10.0) {
                const save_lbl = self.canvas.save();
                self.canvas.clipRect(Rect.ltrb(r.left + 8.0, r.top, max_label_right, r.bottom), .intersect, false);
                self.drawTextCached(self.font_body, resolved.display, r.left + 10.0, by);
                self.canvas.restoreToCount(save_lbl);
            }

            if (item.shortcut.len > 0) {
                self.paint.setColor(if (!item.enabled)
                    Color.rgb(78, 82, 88)
                else if (hovered)
                    Color.argb(220, 255, 255, 255)
                else
                    self.theme.text_muted);
                self.drawTextCached(self.font_mono, item.shortcut, r.right - sw - 10.0, by - 0.5);
            }
        }

        if (clicked) {
            if (self.reconciler != null) {
                self.notifyStateChanged();
                self.markDirty(r);
            } else {
                self.invalidateWindow();
            }
        }
        return clicked;
    }

    /// Renders a floating right-click context menu when `state.open` is true and returns the
    /// 0-based index of the clicked `ContextMenuItem` (automatically closing `state`), or `null`.
    /// Preserves strict two-phase layout determinism (`last_input_rect_count == last_paint_rect_count`)
    /// by resolving dismissal and selection before pushing the `overlayBox` container in `Pass.input`.
    pub fn contextMenu(
        self: *Context,
        menu_id_str: []const u8,
        state: *ContextMenuState,
        width: f32,
        items: []const ContextMenuItem,
    ) ?usize {
        if (!state.open or items.len == 0) return null;

        const menu_rect = self.contextMenuRect(state.anchor_x, state.anchor_y, width, items);
        const native_surface = self.useNativeForSurface(menu_rect);

        if (self.pass == .input) {
            if (state.opened_this_frame) {
                state.opened_this_frame = false;
                self.invalidateWindow();
            } else {
                for (self.key_events) |kev| {
                    if (kev.key == .escape) {
                        state.close();
                        self.invalidateWindow();
                        return null;
                    }
                }
                const mouse_inside = (self.mouse_x >= menu_rect.left and self.mouse_x <= menu_rect.right and
                    self.mouse_y >= menu_rect.top and self.mouse_y <= menu_rect.bottom);
                if ((self.mouse_pressed or self.right_mouse_pressed) and !mouse_inside) {
                    state.close();
                    self.invalidateWindow();
                    return null;
                }
                const nat_captured = if (self.platform_ctx) |pctx| pctx.native_mouse_captured else false;
                if (!native_surface or !nat_captured) {
                    if (self.mouse_released and !self.touch_panning and mouse_inside) {
                        var cur_y: f32 = menu_rect.top + 4.0;
                        const item_left = menu_rect.left + 4.0;
                        const item_right = menu_rect.right - 4.0;
                        const item_h = self.contextMenuItemHeight();
                        for (items, 0..) |item, idx| {
                            const row_h: f32 = if (item.separator) 7.0 else item_h;
                            if (!item.separator and item.enabled) {
                                if (self.mouse_x >= item_left and self.mouse_x <= item_right and
                                    self.mouse_y >= cur_y and self.mouse_y <= cur_y + row_h)
                                {
                                    state.close();
                                    self.active_id = 0;
                                    self.invalidateWindow();
                                    return idx;
                                }
                            }
                            cur_y += row_h;
                        }
                    }
                }
            }
        }

        var scope = self.scopedId(menu_id_str);
        defer scope.end();

        var ov = self.overlayBox(menu_rect, .{
            .preset = .surface_card,
            .bg_color = self.theme.bg_card,
            .border_color = self.theme.border_subtle,
            .corner_radius = 7.0,
            .padding = Padding.xy(4, 4),
            .gap = 0,
        });
        defer ov.end();

        var clicked_idx: ?usize = null;
        for (items, 0..) |item, idx| {
            var item_id = self.scopedId(idx);
            defer item_id.end();
            if (self.contextMenuItem(item)) {
                clicked_idx = idx;
            }
        }

        if (self.pass == .input) {
            if (clicked_idx) |idx| {
                state.close();
                self.active_id = 0;
                self.invalidateWindow();
                return idx;
            }
        }

        return null;
    }

    fn paintDeferredTextContextMenu(
        self: *Context,
        menu_rect: c.sk_rect_t,
        items: []const ContextMenuItem,
        hot_idx: ?usize,
    ) void {
        if (!self.shouldPaint(Rect.outset(menu_rect, 6.0, 6.0))) return;

        const save_cnt = self.canvas.save();
        defer self.canvas.restoreToCount(save_cnt);

        // Drop shadow
        self.paint.setStyle(.fill);
        self.paint.setColor(Color.argb(85, 0, 0, 0));
        self.canvas.drawRoundRect(Rect.outset(menu_rect, 4.0, 4.0), 10.0, 10.0, self.paint);
        self.paint.setColor(Color.argb(135, 0, 0, 0));
        self.canvas.drawRoundRect(Rect.outset(menu_rect, 1.5, 1.5), 8.0, 8.0, self.paint);

        // Card fill & border
        self.paint.setColor(self.theme.bg_panel);
        self.canvas.drawRoundRect(menu_rect, 7.0, 7.0, self.paint);
        self.paint.setStyle(.stroke);
        self.paint.setStrokeWidth(1.0);
        self.paint.setColor(Color.rgb(58, 60, 64));
        self.canvas.drawRoundRect(menu_rect, 7.0, 7.0, self.paint);

        var cur_y: f32 = menu_rect.top + 4.0;
        const item_left = menu_rect.left + 4.0;
        const item_w = (menu_rect.right - menu_rect.left) - 8.0;
        const item_h = self.contextMenuItemHeight();

        for (items, 0..) |item, idx| {
            const row_h: f32 = if (item.separator) 7.0 else item_h;
            const r = Rect.xywh(item_left, cur_y, item_w, row_h);
            if (item.separator) {
                const y = @floor((r.top + r.bottom) * 0.5);
                self.paint.setStyle(.fill);
                self.paint.setColor(self.theme.border_subtle);
                self.canvas.drawRect(Rect.xywh(r.left + 6.0, y, @max(1.0, item_w - 12.0), 1.0), self.paint);
            } else {
                const hovered = item.enabled and (hot_idx != null and hot_idx.? == idx);
                if (hovered) {
                    self.paint.setStyle(.fill);
                    self.paint.setColor(self.theme.accent);
                    self.canvas.drawRoundRect(r, 4.5, 4.5, self.paint);
                }
                const by = r.top + row_h * 0.68;
                self.paint.setStyle(.fill);
                self.paint.setColor(if (!item.enabled)
                    Color.rgb(98, 102, 108)
                else if (hovered)
                    Color.rgb(255, 255, 255)
                else
                    self.theme.text_primary);
                self.drawTextCached(self.font_body, item.label, r.left + 10.0, by);

                if (item.shortcut.len > 0) {
                    const sw = self.measureTextCached(self.font_mono, item.shortcut);
                    self.paint.setColor(if (!item.enabled)
                        Color.rgb(78, 82, 88)
                    else if (hovered)
                        Color.argb(220, 255, 255, 255)
                    else
                        self.theme.text_muted);
                    self.drawTextCached(self.font_mono, item.shortcut, r.right - sw - 10.0, by - 0.5);
                }
            }
            cur_y += row_h;
        }
    }

    fn handleTextInputContextMenu(
        self: *Context,
        wid: WidgetId,
        st: *TextInputState,
        buf: []u8,
        len: *usize,
        allow_newlines: bool,
        allow_image_paste: bool,
    ) struct { changed: bool, visual_dirty: bool, pasted_image: ?platform.ClipboardImage = null } {
        if (!st.ctx_menu_open) return .{ .changed = false, .visual_dirty = false };

        const s = buf[0..@min(len.*, buf.len)];
        const has_sel = st.hasSelection();
        const items = [6]ContextMenuItem{
            .{ .label = "Undo", .shortcut = "Cmd+Z", .enabled = st.undo_valid },
            .{ .separator = true },
            .{ .label = "Cut", .shortcut = "Cmd+X", .enabled = has_sel },
            .{ .label = "Copy", .shortcut = "Cmd+C", .enabled = has_sel },
            .{ .label = "Paste", .shortcut = "Cmd+V", .enabled = true },
            .{ .label = "Select All", .shortcut = "Cmd+A", .enabled = s.len > 0 },
        };
        const menu_rect = self.contextMenuRect(st.ctx_menu_x, st.ctx_menu_y, 176.0, &items);

        var hot_idx: ?usize = null;
        var cur_y: f32 = menu_rect.top + 4.0;
        const item_left = menu_rect.left + 4.0;
        const item_right = menu_rect.right - 4.0;
        const item_h = self.contextMenuItemHeight();
        for (items, 0..) |item, idx| {
            const row_h: f32 = if (item.separator) 7.0 else item_h;
            if (!item.separator and item.enabled) {
                if (self.mouse_x >= item_left and self.mouse_x <= item_right and
                    self.mouse_y >= cur_y and self.mouse_y <= cur_y + row_h)
                {
                    hot_idx = idx;
                }
            }
            cur_y += row_h;
        }

        if (self.pass == .input) {
            if (hot_idx) |hi| {
                self.hot_id = wid ^ (@as(u64, hi + 1) *% 0x9E37_79B9_7F4A_7C15);
                if (self.mouse_pressed and !self.touch_panning) {
                    self.active_id = self.hot_id;
                }
            }
            self.markDirty(Rect.outset(menu_rect, 6.0, 6.0));

            if (st.ctx_menu_opened_this_frame) {
                st.ctx_menu_opened_this_frame = false;
                self.invalidateWindow();
                return .{ .changed = false, .visual_dirty = true };
            }

            for (self.key_events) |kev| {
                if (kev.key == .escape) {
                    st.ctx_menu_open = false;
                    self.invalidateWindow();
                    return .{ .changed = false, .visual_dirty = true };
                }
            }

            const mouse_inside = (self.mouse_x >= menu_rect.left and self.mouse_x <= menu_rect.right and
                self.mouse_y >= menu_rect.top and self.mouse_y <= menu_rect.bottom);
            if ((self.mouse_pressed or self.right_mouse_pressed) and !mouse_inside) {
                st.ctx_menu_open = false;
                self.mouse_pressed = false;
                self.mouse_released = false;
                self.mouse_down = false;
                self.invalidateWindow();
                return .{ .changed = false, .visual_dirty = true };
            }

            if (self.mouse_released and !self.touch_panning and mouse_inside) {
                if (hot_idx) |hi| {
                    st.ctx_menu_open = false;
                    self.active_id = 0;
                    self.focused_id = wid;
                    self.mouse_pressed = false;
                    self.mouse_released = false;
                    self.mouse_down = false;
                    self.invalidateWindow();
                    switch (hi) {
                        0 => {
                            const ch = st.performUndoSwap(buf, len);
                            return .{ .changed = ch, .visual_dirty = true };
                        },
                        2 => {
                            if (st.hasSelection()) {
                                if (self.platform_ctx) |pctx| {
                                    _ = pctx.setClipboardText(s[st.selStart()..st.selEnd()]);
                                }
                                st.saveUndo(buf, len.*);
                                const ch = st.deleteSelection(buf, len);
                                return .{ .changed = ch, .visual_dirty = true };
                            }
                        },
                        3 => {
                            if (st.hasSelection()) {
                                if (self.platform_ctx) |pctx| {
                                    _ = pctx.setClipboardText(s[st.selStart()..st.selEnd()]);
                                }
                            }
                            return .{ .changed = false, .visual_dirty = true };
                        },
                        4 => {
                            if (self.platform_ctx) |pctx| {
                                if (allow_image_paste) {
                                    if (pctx.getClipboardImageAlloc(self.arena)) |clip_img| {
                                        return .{ .changed = false, .visual_dirty = true, .pasted_image = clip_img };
                                    }
                                }
                                if (pctx.getClipboardTextAlloc(self.arena)) |clip| {
                                    st.saveUndo(buf, len.*);
                                    const ch = st.insertBytes(buf, len, clip, allow_newlines);
                                    return .{ .changed = ch, .visual_dirty = true };
                                }
                            }
                            return .{ .changed = false, .visual_dirty = true };
                        },
                        5 => {
                            st.selectAll(s.len);
                            return .{ .changed = false, .visual_dirty = true };
                        },
                        else => {},
                    }
                }
                self.mouse_pressed = false;
                self.mouse_released = false;
                self.mouse_down = false;
            } else if (mouse_inside and (self.mouse_pressed or self.mouse_down or self.right_mouse_pressed)) {
                self.mouse_pressed = false;
                self.mouse_down = false;
                return .{ .changed = false, .visual_dirty = true };
            }
        } else {
            self.deferred_text_menu_rect = menu_rect;
            self.deferred_text_menu_items = items;
            self.deferred_text_menu_len = items.len;
            self.deferred_text_menu_hot_idx = hot_idx;
        }
        return .{ .changed = false, .visual_dirty = false };
    }

    /// Consumes remaining available space minus `reserve_after` along the current container axis.
    pub fn fillSpacer(self: *Context, reserve_after: f32) void {
        const top = &self.stack[self.stack_len - 1];
        const avail = switch (top.direction) {
            .row, .row_wrap => self.availableWidth(),
            .column => self.availableHeight(),
        };
        if (avail > reserve_after + top.gap) {
            self.spacer(avail - reserve_after - top.gap);
        }
    }

    pub fn nextRect(self: *Context, width: f32, height: f32) c.sk_rect_t {
        self.pass_rect_count += 1;
        if (self.platform_ctx) |pctx| {
            pctx.breadcrumbs.ui_rect_count = @truncate(self.pass_rect_count);
        }
        const top = &self.stack[self.stack_len - 1];
        const start_x = if (top.is_scroll and top.scroll_state != null)
            top.content_bounds.left - top.scroll_state.?.scroll_x
        else
            top.content_bounds.left;

        if (top.item_count > 0) {
            switch (top.direction) {
                .column => top.cursor_y += top.gap,
                .row, .row_wrap => top.cursor_x += top.gap,
            }
        }
        top.item_count += 1;

        if (top.direction == .row_wrap) {
            const line_w = @max(0.0, top.content_bounds.right - start_x);
            const req_w = if (width <= 0)
                @max(0.0, top.content_bounds.right - top.cursor_x)
            else if (!top.is_scroll or !top.style.allow_h_scroll)
                @min(width, line_w)
            else
                width;

            if (top.cursor_x > start_x and top.cursor_x + req_w > top.content_bounds.right) {
                top.cursor_x = start_x;
                top.cursor_y += top.row_line_max_h + top.gap;
                top.row_line_max_h = 0;
            }

            const avail_h_wrap = @max(0.0, top.content_bounds.bottom - top.cursor_y);
            const w_wrap = if (width <= 0) @max(0.0, top.content_bounds.right - top.cursor_x) else req_w;
            const h_wrap = if (height <= 0) avail_h_wrap else height;

            const rect_wrap = Rect.xywh(top.cursor_x, top.cursor_y, w_wrap, h_wrap);
            top.row_line_max_h = @max(top.row_line_max_h, h_wrap);
            top.max_child_right = @max(top.max_child_right, rect_wrap.right);
            top.max_child_bottom = @max(top.max_child_bottom, top.cursor_y + top.row_line_max_h);
            top.cursor_x += w_wrap;
            return rect_wrap;
        }

        const avail_w = switch (top.direction) {
            .column => top.content_bounds.right - top.content_bounds.left,
            .row, .row_wrap => @max(0, top.content_bounds.right - top.cursor_x),
        };
        const avail_h = switch (top.direction) {
            .column => @max(0, top.content_bounds.bottom - top.cursor_y),
            .row, .row_wrap => top.content_bounds.bottom - top.content_bounds.top,
        };

        const w = if (width <= 0)
            avail_w
        else if (!top.is_scroll or !top.style.allow_h_scroll)
            @min(width, avail_w)
        else
            width;
        const h = if (height <= 0) avail_h else height;

        const rect = Rect.xywh(top.cursor_x, top.cursor_y, w, h);
        top.max_child_right = @max(top.max_child_right, rect.right);
        top.max_child_bottom = @max(top.max_child_bottom, rect.bottom);
        switch (top.direction) {
            .column => top.cursor_y += h,
            .row, .row_wrap => top.cursor_x += w,
        }
        return rect;
    }

    pub fn spacer(self: *Context, size: f32) void {
        const top = &self.stack[self.stack_len - 1];
        switch (top.direction) {
            .column => _ = self.nextRect(1, size),
            .row, .row_wrap => _ = self.nextRect(size, 1),
        }
    }

    pub fn divider(self: *Context) void {
        const r = self.nextRect(0, 1);
        const div_wid = self.structuralAutoWid(0xD1A1_DE01);
        const div_hash = reconciler_mod.hashValueFields(self.theme.border_subtle);
        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(div_wid, r, div_hash);
        }
        const native_surface = self.useNativeForSurface(r);
        if (native_surface and self.pass == .input) {
            self.emitNativeWidget(.{
                .wid = div_wid,
                .kind = .divider,
                .flags = .{ .in_overlay = self.in_overlay },
                .bounds = r,
                .clip_rect = self.activeClipRect(),
                .bg_color = self.theme.border_subtle,
                .z_order = if (self.in_overlay) 1 else 0,
                .visual_hash = div_hash,
            });
            return;
        }
        if (!native_surface and self.shouldPaint(r)) {
            self.painter().fillRect(r, self.theme.border_subtle, 0);
        }
    }

    fn gaugeAccentColor(self: *const Context, accent_kind: u8) u32 {
        return switch (accent_kind) {
            1 => Color.argb(215, 108, 184, 134), // calm green
            2 => Color.argb(215, 214, 162, 92), // soft amber
            3 => Color.argb(215, 104, 168, 214), // muted blue
            4 => Color.argb(215, 210, 108, 114), // muted red
            else => self.theme.text_muted,
        };
    }

    /// Compact circular arc gauge with centered value text and optional label underneath.
    pub fn ringGauge(self: *Context, label_text: []const u8, value_text: []const u8, ratio: f32, accent_kind: u8, diameter: f32) void {
        const d = @max(diameter, 24.0);
        const total_h = d + (if (label_text.len > 0) @as(f32, 16.0) else 0.0);
        const r = self.nextRect(d + 12.0, total_h);
        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(
                self.structuralAutoWid(0x8146_6A06),
                r,
                hashValueFields(.{ label_text, value_text, ratio, accent_kind, diameter }),
            );
        }
        if (!self.shouldPaint(r)) return;

        const cx = (r.left + r.right) * 0.5;
        const cy = r.top + d * 0.5;
        const radius = d * 0.5 - 3.0;
        const clamped = std.math.clamp(ratio, 0.0, 1.0);

        self.paint.setAntiAlias(true);
        self.paint.setStyle(.stroke);
        self.paint.setStrokeWidth(3.0);
        self.paint.setColor(Color.argb(26, 255, 255, 255));
        self.canvas.drawCircle(cx, cy, radius, self.paint);

        if (clamped > 0.005) {
            if (skia.PathBuilder.init()) |pb| {
                defer pb.deinit();
                const steps: usize = 28;
                const start_ang: f32 = -std.math.pi * 0.5;
                const sweep: f32 = clamped * std.math.pi * 2.0;
                for (0..steps + 1) |si| {
                    const t = @as(f32, @floatFromInt(si)) / @as(f32, @floatFromInt(steps));
                    const ang = start_ang + sweep * t;
                    const px = cx + @cos(ang) * radius;
                    const py = cy + @sin(ang) * radius;
                    if (si == 0) pb.moveTo(px, py) else pb.lineTo(px, py);
                }
                if (pb.detach()) |arc_path| {
                    defer arc_path.deinit();
                    self.paint.setColor(self.gaugeAccentColor(accent_kind));
                    self.canvas.drawPath(arc_path, self.paint);
                } else |_| {}
            } else |_| {}
        }

        if (value_text.len > 0) {
            self.paint.setStyle(.fill);
            self.paint.setColor(self.theme.text_primary);
            const vw = self.measureTextCached(self.font_mono, value_text);
            self.drawTextCached(self.font_mono, value_text, cx - vw * 0.5, cy + 4.0);
        }
        if (label_text.len > 0) {
            self.paint.setStyle(.fill);
            self.paint.setColor(self.theme.text_muted);
            const lw = self.measureTextCached(self.font_mono, label_text);
            self.drawTextCached(self.font_mono, label_text, cx - lw * 0.5, r.top + d + 12.0);
        }
        self.paint.setStrokeWidth(1.0);
    }

    /// Sleek, thin horizontal progress bar aligned for inline table/grid rows.
    pub fn thinProgressBar(self: *Context, ratio: f32, accent_kind: u8, width: f32, height: f32) void {
        const w = @max(width, 16.0);
        const bar_h = std.math.clamp(height, 2.0, 8.0);
        const r = self.nextRect(w, @max(bar_h, 16.0));
        const wid = self.structuralAutoWid(0x7414_B480);
        const clamped = std.math.clamp(ratio, 0.0, 1.0);
        const fill_col = self.gaugeAccentColor(accent_kind);
        const vhash = reconciler_mod.hashValueFields(.{ clamped, accent_kind, width, height });
        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(wid, r, vhash);
        }
        const native_mode = self.useNativeForControl(r);
        if (native_mode and self.pass == .input) {
            self.emitNativeWidget(.{
                .wid = wid,
                .kind = .progress,
                .flags = .{ .in_overlay = self.in_overlay },
                .bounds = r,
                .clip_rect = self.activeClipRect(),
                .fg_color = fill_col,
                .float_val = clamped,
                .min_val = 0.0,
                .max_val = 1.0,
                .z_order = if (self.in_overlay) 1 else 0,
                .visual_hash = vhash,
            });
            return;
        }
        if (!native_mode and self.shouldPaint(r)) {
            const p = self.painter();
            const cy = (r.top + r.bottom) * 0.5;
            const top_y = cy - bar_h * 0.5;
            const bar_r = c.sk_rect_t{ .left = r.left, .top = top_y, .right = r.left + w, .bottom = top_y + bar_h };
            const rad = bar_h * 0.5;
            p.fillRect(bar_r, Color.argb(24, 255, 255, 255), rad);

            const fill_w = w * clamped;
            if (fill_w >= 1.0) {
                const fill_r = c.sk_rect_t{ .left = r.left, .top = top_y, .right = r.left + fill_w, .bottom = top_y + bar_h };
                p.fillRect(fill_r, fill_col, rad);
            }
        }
    }

    pub fn isHovered(self: *const Context, rect: c.sk_rect_t) bool {
        if (self.isBlockedByOverlay(self.mouse_x, self.mouse_y)) {
            return false;
        }
        const visible = self.clampToActiveScrollViewport(rect);
        if (visible.right <= visible.left or visible.bottom <= visible.top) return false;
        return self.mouse_x >= visible.left and
            self.mouse_x <= visible.right and
            self.mouse_y >= visible.top and
            self.mouse_y <= visible.bottom;
    }

    pub fn trackInteraction(self: *Context, wid: WidgetId, hit_rect: c.sk_rect_t, dirty_rect: c.sk_rect_t) bool {
        const hovered = self.isHovered(hit_rect);
        if (self.pass == .input) {
            if (hovered) {
                self.hot_id = wid;
                if (self.mouse_pressed and !self.touch_panning) {
                    self.active_id = wid;
                }
            }
            const hover_changed = (hovered and self.prev_hot_id != wid) or (!hovered and self.prev_hot_id == wid);
            const active_changed = (self.active_id == wid and self.mouse_pressed) or
                (self.prev_active_id == wid and self.mouse_released);
            if (hover_changed or active_changed) {
                self.markDirty(dirty_rect);
            }
            if (self.touch_panning) {
                if (self.mouse_released and self.active_id == wid) {
                    self.active_id = 0;
                }
                return false;
            }
            return hovered and (self.active_id == wid) and self.mouse_released;
        }
        return false;
    }

    /// Compares `visual_hash` against the retained 4-way visual-state cache for `wid` during
    /// `Pass.input` and marks `dirty_rect` dirty if an existing widget's rendered state changed
    /// (for example, programmatic `.selected` or `.meta` updates without pointer hover).
    pub fn trackVisualState(self: *Context, wid: WidgetId, visual_hash: u64, dirty_rect: c.sk_rect_t) void {
        if (self.pass != .input or wid == 0) return;
        self.visual_state_tick +%= 1;
        const tick = self.visual_state_tick;
        const set_idx: usize = @intCast((wid ^ (wid >> 17)) & (VisualStateSets - 1));
        const base = set_idx * VisualStateWays;

        var empty_way: ?usize = null;
        var lru_way: usize = 0;
        var max_age: u32 = 0;

        for (0..VisualStateWays) |w| {
            const slot = &self.visual_state_slots[base + w];
            if (slot.wid == wid) {
                if (slot.hash != visual_hash) {
                    slot.hash = visual_hash;
                    self.markDirty(dirty_rect);
                }
                slot.last_used_tick = tick;
                return;
            }
            if (slot.wid == 0 and empty_way == null) {
                empty_way = w;
            }
            const age = tick -% slot.last_used_tick;
            if (age >= max_age) {
                max_age = age;
                lru_way = w;
            }
        }

        const dst_way = empty_way orelse lru_way;
        self.visual_state_slots[base + dst_way] = .{
            .wid = wid,
            .hash = visual_hash,
            .last_used_tick = tick,
        };
    }

    // ========================================================================
    // Widgets (Using Cached SkTextBlobs)
    // ========================================================================

    pub fn heading(self: *Context, text: []const u8) void {
        const r = self.nextRect(0, self.ux.heading_h);
        const wid = self.structuralAutoWid(0x4EAD_1460);
        const vhash = reconciler_mod.hashValueFields(.{ text, self.theme.text_primary, self.font_sizes.title });
        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(wid, r, vhash);
        }
        const native_surface = self.useNativeForSurface(r);
        if (native_surface and self.pass == .input) {
            self.emitNativeWidget((graphics.NativeWidgetDesc{
                .wid = wid,
                .kind = .label,
                .font_role = .title,
                .font_size = self.font_sizes.title,
                .flags = .{ .in_overlay = self.in_overlay },
                .bounds = r,
                .clip_rect = self.activeClipRect(),
                .fg_color = self.theme.text_primary,
                .z_order = if (self.in_overlay) 1 else 0,
                .visual_hash = vhash,
            }).withText(text));
            return;
        }
        if (!native_surface and self.shouldPaint(r)) {
            self.painter().drawText(.title, text, r.left, r.top + self.ux.heading_baseline_y, self.theme.text_primary);
        }
    }

    pub fn label(self: *Context, text: []const u8, color: ?u32) void {
        const top = &self.stack[self.stack_len - 1];
        const w: f32 = if (top.direction != .column) self.measureTextRole(.body, text) + 4.0 else 0.0;
        const r = self.nextRect(w, self.ux.label_h);
        const eff_col = color orelse self.theme.text_muted;
        const wid = self.structuralAutoWid(0x1ABE_1001);
        const vhash = reconciler_mod.hashValueFields(.{ text, eff_col, self.font_sizes.body });
        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(wid, r, vhash);
        }
        const native_surface = self.useNativeForSurface(r);
        if (native_surface and self.pass == .input) {
            self.emitNativeWidget((graphics.NativeWidgetDesc{
                .wid = wid,
                .kind = .label,
                .font_role = .body,
                .font_size = self.font_sizes.body,
                .flags = .{ .in_overlay = self.in_overlay },
                .bounds = r,
                .clip_rect = self.activeClipRect(),
                .fg_color = eff_col,
                .z_order = if (self.in_overlay) 1 else 0,
                .visual_hash = vhash,
            }).withText(text));
            return;
        }
        if (!native_surface and self.shouldPaint(r)) {
            self.painter().drawText(.body, text, r.left, r.top + self.ux.label_baseline_y, eff_col);
        }
    }

    pub fn monoLabel(self: *Context, text: []const u8, color: ?u32) void {
        const top = &self.stack[self.stack_len - 1];
        const w: f32 = if (top.direction != .column) self.measureTextRole(.mono, text) + 4.0 else 0.0;
        const r = self.nextRect(w, self.ux.label_h);
        const eff_col = color orelse self.theme.text_primary;
        const wid = self.structuralAutoWid(0x3040_1AB1);
        const vhash = reconciler_mod.hashValueFields(.{ text, eff_col, self.font_sizes.mono });
        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(wid, r, vhash);
        }
        const native_surface = self.useNativeForSurface(r);
        if (native_surface and self.pass == .input) {
            self.emitNativeWidget((graphics.NativeWidgetDesc{
                .wid = wid,
                .kind = .label,
                .font_role = .mono,
                .font_size = self.font_sizes.mono,
                .flags = .{ .in_overlay = self.in_overlay },
                .bounds = r,
                .clip_rect = self.activeClipRect(),
                .fg_color = eff_col,
                .z_order = if (self.in_overlay) 1 else 0,
                .visual_hash = vhash,
            }).withText(text));
            return;
        }
        if (!native_surface and self.shouldPaint(r)) {
            self.painter().drawText(.mono, text, r.left, r.top + self.ux.label_baseline_y, eff_col);
        }
    }

    pub fn badge(self: *Context, text: []const u8, bg_color: u32, text_color: u32) void {
        const text_w = self.measureTextRole(.mono, text);
        const r = self.nextRect(text_w + self.ux.badge_pad_x * 2.0, self.ux.badge_h);
        const wid = self.structuralAutoWid(0xBAD6_E001);
        const vhash = reconciler_mod.hashValueFields(.{ text, bg_color, text_color, self.font_sizes.mono });
        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(wid, r, vhash);
        }
        const native_surface = self.useNativeForSurface(r);
        if (native_surface and self.pass == .input) {
            self.emitNativeWidget((graphics.NativeWidgetDesc{
                .wid = wid,
                .kind = .label,
                .font_role = .mono,
                .font_size = self.font_sizes.mono,
                .flags = .{ .is_badge = true, .in_overlay = self.in_overlay },
                .bounds = r,
                .clip_rect = self.activeClipRect(),
                .corner_radius = self.ux.badge_radius,
                .bg_color = bg_color,
                .fg_color = text_color,
                .z_order = if (self.in_overlay) 1 else 0,
                .visual_hash = vhash,
            }).withText(text));
            return;
        }
        if (!native_surface and self.shouldPaint(r)) {
            const p = self.painter();
            p.fillRect(r, bg_color, self.ux.badge_radius);
            p.drawText(.mono, text, r.left + self.ux.badge_pad_x, r.top + 16.5, text_color);
        }
    }

    pub fn pollClickControl(self: *Context, wid: WidgetId, rect: c.sk_rect_t, native_mode: bool) bool {
        if (!native_mode) return self.trackInteraction(wid, rect, rect);
        if (self.pass != .input) return false;
        if (self.platform_ctx) |pctx| {
            if (pctx.consumeNativeEvent(wid, .clicked) != null) return true;
            if (!pctx.native_mouse_captured) {
                return self.trackInteraction(wid, rect, rect);
            }
            return false;
        }
        return self.trackInteraction(wid, rect, rect);
    }

    pub fn button(self: *Context, widget_id_str: []const u8, text: []const u8, width: f32) bool {
        const wid = id(widget_id_str);
        const r = self.nextRect(width, self.ux.button_h);
        const native_mode = self.useNativeForControl(r);
        const clicked = self.pollClickControl(wid, r, native_mode);
        const vhash = reconciler_mod.hashValueFields(.{
            text,
            self.hot_id == wid,
            self.active_id == wid and self.mouse_down,
            self.theme.accent,
            self.theme.text_primary,
        });

        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(wid, r, vhash);
        }

        if (native_mode and self.pass == .input) {
            self.emitNativeWidget((graphics.NativeWidgetDesc{
                .wid = wid,
                .kind = .button,
                .variant = @backingInt(graphics.NativeButtonVariant.primary),
                .font_role = .body,
                .font_size = self.font_sizes.body,
                .flags = .{ .in_overlay = self.in_overlay },
                .bounds = r,
                .clip_rect = self.activeClipRect(),
                .corner_radius = self.ux.card_radius,
                .bg_color = self.theme.accent,
                .fg_color = self.theme.text_primary,
                .accent_color = self.theme.accent,
                .z_order = if (self.in_overlay) 1 else 0,
                .visual_hash = vhash,
            }).withText(text));
        }

        if (!native_mode and self.shouldPaint(r)) {
            const hovered = (self.hot_id == wid);
            const is_active = (self.active_id == wid and self.mouse_down);

            const bg = if (is_active and hovered)
                self.theme.accent_active
            else if (hovered)
                self.theme.accent_hover
            else
                self.theme.accent;

            const p = self.painter();
            p.fillRect(r, bg, self.ux.card_radius);

            const text_w = self.measureTextRole(.body, text);
            const text_x = r.left + @max(self.ux.button_pad_x, ((r.right - r.left) - text_w) * 0.5);
            p.drawText(.body, text, text_x, r.top + 23, self.theme.text_primary);
        }

        if (clicked) {
            if (self.reconciler != null) {
                self.notifyStateChanged();
                self.markDirty(r);
            } else {
                self.invalidateWindow();
            }
        }
        return clicked;
    }

    pub fn tabButton(self: *Context, widget_id_str: []const u8, text: []const u8, selected: bool) bool {
        const wid = id(widget_id_str);
        const r = self.nextRect(0, self.ux.tab_h);
        const native_mode = self.useNativeForControl(r);
        const clicked = self.pollClickControl(wid, r, native_mode);
        const vhash = reconciler_mod.hashValueFields(.{
            text,
            selected,
            self.hot_id == wid,
            self.theme.bg_card,
            self.theme.accent_hover,
            self.theme.text_primary,
        });

        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(wid, r, vhash);
        }

        if (native_mode and self.pass == .input) {
            self.emitNativeWidget((graphics.NativeWidgetDesc{
                .wid = wid,
                .kind = .button,
                .variant = @backingInt(graphics.NativeButtonVariant.tab),
                .font_role = .body,
                .font_size = self.font_sizes.body,
                .flags = .{ .selected = selected, .in_overlay = self.in_overlay },
                .bounds = r,
                .clip_rect = self.activeClipRect(),
                .corner_radius = self.ux.card_radius,
                .bg_color = if (selected) Color.withAlpha(self.theme.accent, 52) else Color.transparent,
                .fg_color = if (selected) self.theme.text_primary else self.theme.text_muted,
                .border_color = self.theme.text_muted,
                .accent_color = self.theme.accent_hover,
                .z_order = if (self.in_overlay) 1 else 0,
                .visual_hash = vhash,
            }).withText(text));
        }

        if (!native_mode and self.shouldPaint(r)) {
            const p = self.painter();
            const hovered = (self.hot_id == wid);
            if (selected or hovered) {
                p.fillRect(r, if (selected) self.theme.bg_card else self.theme.control_bg, self.ux.card_radius);
            }

            if (selected) {
                const bar = Rect.xywh(r.left + 4, r.top + 8, 3.5, (r.bottom - r.top) - 16);
                p.fillRect(bar, self.theme.accent_hover, 2);
            }

            p.drawText(.body, text, r.left + 16, r.top + 23, if (selected) self.theme.text_primary else self.theme.text_muted);
        }

        if (clicked) {
            if (self.reconciler != null) {
                self.notifyStateChanged();
                self.markDirty(r);
            } else {
                self.invalidateWindow();
            }
        }
        return clicked;
    }

    pub fn toggle(self: *Context, widget_id_str: []const u8, text: []const u8, value: *bool) bool {
        const wid = id(widget_id_str);
        const r = self.nextRect(0, self.ux.toggle_h);
        const native_mode = self.useNativeForControl(r);

        var changed = false;
        if (native_mode) {
            if (self.pass == .input) {
                if (self.platform_ctx) |pctx| {
                    if (pctx.consumeNativeEvent(wid, .toggled)) |ev| {
                        if (ev.bool_val != value.*) {
                            value.* = ev.bool_val;
                            changed = true;
                        }
                    } else if (!pctx.native_mouse_captured and self.trackInteraction(wid, r, r)) {
                        value.* = !value.*;
                        changed = true;
                    }
                } else if (self.trackInteraction(wid, r, r)) {
                    value.* = !value.*;
                    changed = true;
                }
            }
        } else {
            const clicked = self.trackInteraction(wid, r, r);
            if (self.pass == .input and clicked) {
                value.* = !value.*;
                changed = true;
            }
        }

        if (self.pass == .input and changed) {
            if (self.reconciler != null) {
                self.notifyStateChanged();
                self.markDirty(r);
            } else {
                self.invalidateWindow();
            }
        }

        const vhash = reconciler_mod.hashValueFields(.{ text, value.*, self.theme.accent, self.theme.text_primary });
        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(wid, r, vhash);
        }

        if (native_mode and self.pass == .input) {
            self.emitNativeWidget((graphics.NativeWidgetDesc{
                .wid = wid,
                .kind = .toggle,
                .font_role = .body,
                .font_size = self.font_sizes.body,
                .flags = .{ .in_overlay = self.in_overlay },
                .bounds = r,
                .clip_rect = self.activeClipRect(),
                .fg_color = self.theme.text_primary,
                .accent_color = self.theme.accent,
                .bool_val = value.*,
                .z_order = if (self.in_overlay) 1 else 0,
                .visual_hash = vhash,
            }).withText(text));
        }

        if (!native_mode and self.shouldPaint(r)) {
            const p = self.painter();
            p.drawText(.body, text, r.left, r.top + 20, self.theme.text_primary);

            const pill_w = self.ux.toggle_pill_w;
            const pill_h = self.ux.toggle_pill_h;
            const pill_x = r.right - pill_w;
            const pill_y = r.top + 4;
            const pill_rect = Rect.xywh(pill_x, pill_y, pill_w, pill_h);

            p.fillRect(pill_rect, if (value.*) self.theme.accent else self.theme.control_bg, pill_h * 0.5);

            const knob_x = if (value.*) pill_x + pill_w - 11 else pill_x + 11;
            const knob_y = pill_y + pill_h * 0.5;
            p.fillCircle(knob_x, knob_y, 8.0, Color.white);
        }

        return changed;
    }

    pub fn slider(
        self: *Context,
        widget_id_str: []const u8,
        text: []const u8,
        value: *f32,
        min_val: f32,
        max_val: f32,
    ) bool {
        const wid = id(widget_id_str);
        const r = self.nextRect(0, self.ux.slider_h);
        const native_mode = self.useNativeForControl(r);

        const track_y = r.top + 34;
        const track_left = r.left + 6;
        const track_right = r.right - 6;
        const track_w = @max(1.0, track_right - track_left);
        const hit_rect = Rect.ltrb(r.left, r.top + 18, r.right, r.bottom);

        var changed = false;
        if (native_mode) {
            if (self.pass == .input) {
                if (self.platform_ctx) |pctx| {
                    if (pctx.consumeNativeEvent(wid, .value_changed)) |ev| {
                        const clamped = std.math.clamp(ev.float_val, min_val, max_val);
                        if (clamped != value.*) {
                            value.* = clamped;
                            changed = true;
                        }
                    } else if (!pctx.native_mouse_captured) {
                        _ = self.trackInteraction(wid, hit_rect, r);
                        if (self.active_id == wid and self.mouse_down) {
                            const norm = std.math.clamp((self.mouse_x - track_left) / track_w, 0.0, 1.0);
                            const new_val = min_val + norm * (max_val - min_val);
                            if (new_val != value.*) {
                                value.* = new_val;
                                changed = true;
                            }
                        }
                    }
                }
            }
        } else {
            _ = self.trackInteraction(wid, hit_rect, r);
            if (self.pass == .input and self.active_id == wid and self.mouse_down) {
                const norm = std.math.clamp((self.mouse_x - track_left) / track_w, 0.0, 1.0);
                const new_val = min_val + norm * (max_val - min_val);
                if (new_val != value.*) {
                    value.* = new_val;
                    changed = true;
                }
            }
        }

        if (self.pass == .input and changed) {
            if (self.reconciler != null) {
                self.notifyStateChanged();
                self.markDirty(Rect.outset(r, 4.0, 4.0));
            } else {
                self.invalidateWindow();
            }
        }

        const vhash = reconciler_mod.hashValueFields(.{
            text,
            value.*,
            min_val,
            max_val,
            self.hot_id == wid,
            self.active_id == wid and self.mouse_down,
            self.theme.accent,
        });
        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(wid, Rect.outset(r, 4.0, 4.0), vhash);
        }

        const val_str = self.fmt("{d:.2}", .{value.*});
        if (native_mode and self.pass == .input) {
            self.emitNativeWidget((graphics.NativeWidgetDesc{
                .wid = wid,
                .kind = .slider,
                .font_role = .body,
                .font_size = self.font_sizes.body,
                .flags = .{ .in_overlay = self.in_overlay },
                .bounds = r,
                .clip_rect = self.activeClipRect(),
                .fg_color = self.theme.text_primary,
                .border_color = self.theme.text_muted,
                .accent_color = self.theme.accent,
                .float_val = value.*,
                .min_val = min_val,
                .max_val = max_val,
                .z_order = if (self.in_overlay) 1 else 0,
                .visual_hash = vhash,
            }).withText(text).withAuxText(val_str));
        }

        if (!native_mode and self.shouldPaint(r)) {
            const p = self.painter();
            const norm = std.math.clamp((value.* - min_val) / (max_val - min_val), 0.0, 1.0);
            const thumb_x = track_left + norm * track_w;

            p.drawText(.body, text, r.left, r.top + 15, self.theme.text_primary);

            const val_w = self.measureTextRole(.mono, val_str);
            p.drawText(.mono, val_str, r.right - val_w, r.top + 15, self.theme.text_muted);

            p.fillRect(Rect.xywh(track_left, track_y - 3, track_w, 6), self.theme.control_bg, 3);
            p.fillRect(Rect.xywh(track_left, track_y - 3, thumb_x - track_left, 6), self.theme.accent, 3);

            const is_dragging = (self.active_id == wid and self.mouse_down);
            const hovered = (self.hot_id == wid);
            p.fillCircle(thumb_x, track_y, if (is_dragging) 8.5 else 7.0, if (is_dragging or hovered) self.theme.accent_hover else Color.white);
        }

        return changed;
    }

    // ========================================================================
    // Declarative Auto-ID Widgets (`btn`, `tab`, `checkbox`, `sliderFloat`, `titlebar`, `listItem`)
    // ========================================================================

    /// Renders a section header label (with optional top divider when not the first item in a container).
    pub fn sectionHeader(self: *Context, text: []const u8) void {
        const top = &self.stack[self.stack_len - 1];
        if (top.item_count > 0) {
            self.divider();
        }
        self.label(text, null);
    }

    pub const SectionHeaderResult = struct {
        expanded: bool,
        action_clicked: bool = false,
        right_clicked: bool = false,
    };

    pub const TreeFolderResult = struct {
        expanded: bool,
        clicked: bool = false,
        right_clicked: bool = false,
    };

    /// Renders an interactive collapsible sidebar section header with a vector chevron (`.chevron_down` / `.chevron_right`),
    /// section title, and optional right-aligned count badge (`badge_text`).
    /// Toggles `expanded.*` when clicked and returns the current `expanded.*` state.
    pub fn collapsibleSection(
        self: *Context,
        raw_label: []const u8,
        expanded: *bool,
        badge_text: []const u8,
    ) bool {
        return self.collapsibleSectionWithAction(raw_label, expanded, badge_text, "").expanded;
    }

    /// Renders a collapsible sidebar section header with an optional inline action button (e.g. `"↺"`).
    pub fn collapsibleSectionWithAction(
        self: *Context,
        raw_label: []const u8,
        expanded: *bool,
        badge_text: []const u8,
        action_label: []const u8,
    ) SectionHeaderResult {
        const top = &self.stack[self.stack_len - 1];
        if (top.item_count > 0) {
            self.divider();
        }

        const resolved = self.resolveIdAndLabel(raw_label);
        const h: f32 = 22.0;
        const r = self.nextRect(0, h);
        const native_surface = self.useNativeForSurface(r);

        const has_action = (action_label.len > 0);
        const act_wid = resolved.wid ^ 0x5EC7_104A_C701;
        const should_paint = self.shouldPaint(r);
        const row_hovered = if (self.pass == .input) self.isHovered(r) else false;
        const need_act_geom = has_action and
            (native_surface or should_paint or row_hovered or self.isTouchMode() or self.prev_hot_id == act_wid or self.prev_active_id == act_wid);

        const bw = if (badge_text.len > 0 and (native_surface or should_paint or need_act_geom))
            self.measureTextRole(.mono, badge_text)
        else
            0.0;
        const pill_w = if (badge_text.len > 0) @max(18.0, bw + 10.0) else 0.0;
        const act_right = if (badge_text.len > 0) r.right - pill_w - 8.0 else r.right - 4.0;
        const act_rect = Rect.xywh(act_right - 18.0, r.top + 2.0, 18.0, 18.0);

        var action_clicked = false;
        if (need_act_geom) {
            action_clicked = self.pollClickControl(act_wid, act_rect, native_surface);
        }
        const over_action = need_act_geom and self.isHovered(act_rect);
        const hdr_rect = if (native_surface and has_action)
            Rect.ltrb(r.left, r.top, @max(r.left + 20.0, act_rect.left - 2.0), r.bottom)
        else
            r;
        const clicked = if (!action_clicked and !over_action)
            self.pollClickControl(resolved.wid, hdr_rect, native_surface)
        else
            false;
        var right_clicked = false;

        const vhash = reconciler_mod.hashValueFields(.{
            resolved.display,
            expanded.*,
            badge_text,
            action_label,
            self.hot_id == resolved.wid,
            self.hot_id == act_wid,
            self.isTouchMode(),
            self.theme.text_primary,
            self.theme.text_muted,
        });

        if (self.pass == .input) {
            if (clicked) {
                expanded.* = !expanded.*;
                if (self.reconciler != null) {
                    self.notifyStateChanged();
                    self.markDirty(r);
                } else {
                    self.requestNextFrame();
                }
            } else if (action_clicked) {
                if (self.reconciler != null) {
                    self.notifyStateChanged();
                    self.markDirty(r);
                } else {
                    self.invalidateWindow();
                }
            } else if (self.right_mouse_pressed and row_hovered) {
                right_clicked = true;
                self.markDirty(r);
                if (self.reconciler != null) self.notifyStateChanged();
            }

            self.recordReconcilerWidget(resolved.wid, r, vhash);

            if (native_surface) {
                const hovered = (self.hot_id == resolved.wid or self.hot_id == act_wid);
                const fg = if (hovered) self.theme.text_primary else self.theme.text_muted;
                const clip = self.activeClipRect();
                const z: u32 = if (self.in_overlay) 1 else 0;
                const row_right = if (has_action) @max(r.left + 20.0, act_rect.left - 2.0) else r.right;
                self.emitNativeWidget((graphics.NativeWidgetDesc{
                    .wid = resolved.wid,
                    .kind = .button,
                    .variant = @backingInt(graphics.NativeButtonVariant.tab),
                    .font_role = .body_bold,
                    .font_size = 11.5,
                    .flags = .{ .in_overlay = self.in_overlay },
                    .icon_id = @backingInt(if (expanded.*) Icon.chevron_down else Icon.chevron_right) + 1,
                    .bounds = Rect.ltrb(r.left, r.top, row_right, r.bottom),
                    .clip_rect = clip,
                    .corner_radius = 4.0,
                    .bg_color = if (hovered) self.theme.control_bg else Color.transparent,
                    .fg_color = fg,
                    .border_color = self.theme.text_muted,
                    .z_order = z,
                    .visual_hash = vhash,
                }).withText(resolved.display).withAuxText(if (!has_action) badge_text else ""));
                if (has_action) {
                    const act_hovered = (self.hot_id == act_wid);
                    self.emitNativeWidget((graphics.NativeWidgetDesc{
                        .wid = act_wid,
                        .kind = .button,
                        .variant = @backingInt(graphics.NativeButtonVariant.toolbar),
                        .font_role = .mono,
                        .font_size = 11.5,
                        .flags = .{ .borderless = true, .in_overlay = self.in_overlay },
                        .bounds = act_rect,
                        .clip_rect = clip,
                        .corner_radius = 4.0,
                        .bg_color = if (act_hovered) self.theme.control_hover else Color.transparent,
                        .fg_color = if (act_hovered) self.theme.text_primary else self.theme.text_muted,
                        .z_order = z,
                        .visual_hash = vhash,
                    }).withText(action_label));
                }
                if (has_action and badge_text.len > 0) {
                    const pill_r = Rect.xywh(r.right - pill_w - 4.0, r.top + 3.0, pill_w, 16.0);
                    self.emitNativeWidget((graphics.NativeWidgetDesc{
                        .wid = resolved.wid ^ 0x5EC7_BAD6,
                        .kind = .label,
                        .font_role = .mono,
                        .font_size = 10.5,
                        .flags = .{ .is_badge = true, .in_overlay = self.in_overlay },
                        .bounds = pill_r,
                        .clip_rect = clip,
                        .corner_radius = 8.0,
                        .bg_color = self.theme.control_bg,
                        .fg_color = self.theme.text_muted,
                        .z_order = z,
                        .visual_hash = vhash,
                    }).withText(badge_text));
                }
            }
        }

        if (!native_surface and should_paint) {
            const hovered = (self.hot_id == resolved.wid or self.hot_id == act_wid);
            if (hovered) {
                self.paint.setStyle(.fill);
                self.paint.setColor(self.theme.control_bg);
                self.canvas.drawRoundRect(r, 4.0, 4.0, self.paint);
            }

            const chevron_rect = Rect.xywh(r.left + 4.0, r.top + 3.0, 14.0, 16.0);
            const fg = if (hovered) self.theme.text_primary else Color.rgb(204, 206, 210);
            self.drawIcon(if (expanded.*) .chevron_down else .chevron_right, chevron_rect, fg);

            const label_max_right = (if (has_action) act_rect.left else act_right) - 4.0;
            if (label_max_right > r.left + 20.0) {
                const save_hdr = self.canvas.save();
                defer self.canvas.restoreToCount(save_hdr);
                self.canvas.clipRect(Rect.ltrb(r.left + 20.0, r.top, label_max_right, r.bottom), .intersect, false);
                self.paint.setStyle(.fill);
                self.paint.setColor(fg);
                self.drawTextCached(self.font_body, resolved.display, r.left + 20.0, r.top + 15.0);
            }

            if (has_action) {
                const act_hovered = (self.hot_id == act_wid);
                self.paint.setStyle(.fill);
                self.paint.setColor(if (act_hovered) self.theme.control_hover else Color.transparent);
                if (act_hovered) self.canvas.drawRoundRect(act_rect, 4.0, 4.0, self.paint);
                const aw = self.measureTextCached(self.font_mono, action_label);
                self.paint.setColor(if (act_hovered) self.theme.text_primary else self.theme.text_muted);
                self.drawTextCached(self.font_mono, action_label, act_rect.left + (18.0 - aw) * 0.5, r.top + 15.0);
            }

            if (badge_text.len > 0) {
                const pill_r = Rect.xywh(r.right - pill_w - 4.0, r.top + 3.0, pill_w, 16.0);
                self.paint.setStyle(.fill);
                self.paint.setColor(self.theme.control_bg);
                self.canvas.drawRoundRect(pill_r, 8.0, 8.0, self.paint);

                self.paint.setColor(self.theme.text_muted);
                self.drawTextCached(self.font_mono, badge_text, pill_r.left + (pill_w - bw) * 0.5, r.top + 14.5);
            }
        }

        return .{ .expanded = expanded.*, .action_clicked = action_clicked, .right_clicked = right_clicked };
    }

    /// Auto-ID button with expressive `Size` support (`.w = .fill`, `.w = .half`, `.w = .px(120)`, `.w = .auto`).
    /// Supports `"Label##disambiguator"` syntax or `uic.scopedId(i)` in loops, optional leading vector `icon`,
    /// and automatic right-aligned shortcut keycap rendering when `shortcut` is set or label ends with ` (F5)`.
    pub fn btn(self: *Context, raw_label: []const u8, opts: ButtonOptions) bool {
        const resolved_label = self.resolveIdAndLabel(raw_label);
        const wid = if (opts.id_override) |ovr| self.resolveIdAndLabel(ovr).wid else resolved_label.wid;
        const display_text = resolved_label.display;
        const top = &self.stack[self.stack_len - 1];
        const max_fit_w = if (top.direction == .row_wrap)
            (top.content_bounds.right - top.content_bounds.left)
        else
            self.availableWidth();
        const w = switch (opts.w) {
            .fit => |bounds| std.math.clamp(
                self.measureTextRole(.body, display_text) + self.ux.button_pad_x * 2.0,
                bounds.min,
                @max(bounds.min, @min(max_fit_w, bounds.max)),
            ),
            else => self.resolveWidth(opts.w),
        };
        const r = self.nextRect(w, opts.h);
        const native_mode = self.useNativeForControl(r);
        const clicked = self.pollClickControl(wid, r, native_mode);

        // Extract trailing parenthesized keycap e.g. "Launch / Continue (F5)" -> label="Launch / Continue", keycap="F5"
        var main_label = display_text;
        var keycap = opts.shortcut;
        if (keycap.len == 0 and main_label.len > 4 and main_label[main_label.len - 1] == ')') {
            if (std.mem.lastIndexOfLinear(u8, main_label, " (")) |open_idx| {
                const inner = main_label[open_idx + 2 .. main_label.len - 1];
                if (inner.len >= 1 and inner.len <= 9) {
                    keycap = inner;
                    main_label = main_label[0..open_idx];
                }
            }
        }

        const vhash = reconciler_mod.hashValueFields(.{
            display_text,
            opts.shortcut,
            opts.variant,
            opts.icon,
            opts.icon_color,
            self.hot_id == wid,
            self.active_id == wid and self.mouse_down,
            self.theme.accent,
            self.theme.text_primary,
        });

        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(wid, r, vhash);
        }

        const is_primary = (opts.variant == .primary);
        const is_danger = (opts.variant == .danger);

        if (native_mode and self.pass == .input) {
            const nat_variant: graphics.NativeButtonVariant = switch (opts.variant) {
                .primary => .primary,
                .danger => .danger,
                .toolbar => .toolbar,
                .secondary => .standard,
            };
            const nat_bg = if (is_primary)
                self.theme.accent
            else if (is_danger)
                self.theme.danger
            else
                self.theme.control_bg;
            const nat_fg = if (is_primary or is_danger) Color.rgb(248, 250, 252) else self.theme.text_primary;
            self.emitNativeWidget((graphics.NativeWidgetDesc{
                .wid = wid,
                .kind = .button,
                .variant = @backingInt(nat_variant),
                .font_role = .body,
                .font_size = self.font_sizes.body,
                .flags = .{ .in_overlay = self.in_overlay },
                .icon_id = if (opts.icon) |ic| @backingInt(ic) + 1 else 0,
                .bounds = r,
                .clip_rect = self.activeClipRect(),
                .corner_radius = self.ux.control_radius,
                .bg_color = nat_bg,
                .fg_color = nat_fg,
                .border_color = self.theme.border_subtle,
                .accent_color = self.theme.accent,
                .z_order = if (self.in_overlay) 1 else 0,
                .visual_hash = vhash,
            }).withText(main_label).withAuxText(keycap));
        }

        if (!native_mode and self.shouldPaint(r)) {
            const p = self.painter();
            const hovered = (self.hot_id == wid);
            const is_active = (self.active_id == wid and self.mouse_down);
            const btn_w = r.right - r.left;

            const rad = self.ux.control_radius;
            const bg = if (is_primary)
                (if (is_active and hovered)
                    self.theme.accent_active
                else if (hovered)
                    self.theme.accent_hover
                else
                    self.theme.accent)
            else if (is_danger)
                (if (is_active and hovered)
                    Color.rgb(196, 52, 52)
                else if (hovered)
                    Color.rgb(252, 96, 96)
                else
                    self.theme.danger)
            else
                (if (is_active and hovered)
                    self.theme.bg_card
                else if (hovered)
                    self.theme.control_hover
                else
                    self.theme.control_bg);

            p.fillRect(r, bg, rad);

            // Subtle top specular highlight
            if (!is_active) {
                p.fillRect(
                    Rect.xywh(r.left + 4.0, r.top + 1.0, @max(1.0, btn_w - 8.0), 1.0),
                    if (hovered) Color.argb(28, 255, 255, 255) else Color.argb(14, 255, 255, 255),
                    0,
                );
            }

            // Crisp 1px border (accent/danger border for semantic variants, neutral charcoal otherwise)
            const border_col = if (hovered)
                (opts.icon_color orelse (if (is_primary)
                    self.theme.accent_hover
                else if (is_danger)
                    Color.rgb(255, 136, 136)
                else
                    Color.rgb(92, 96, 102)))
            else if (is_primary)
                self.theme.accent_hover
            else if (is_danger)
                self.theme.danger
            else
                self.theme.border_subtle;
            p.strokeRect(r, border_col, 1.0, rad);

            const save_cnt = p.save();
            defer p.restoreToCount(save_cnt);
            p.clipRect(Rect.ltrb(r.left + 2.0, r.top, r.right - 2.0, r.bottom));

            const baseline_y = r.top + opts.h * 0.65;
            const fg = if (hovered or is_primary or is_danger) Color.rgb(248, 250, 252) else self.theme.text_primary;

            if (opts.variant == .toolbar or btn_w < 110.0) {
                // Compact centered icon + label (for horizontal button rows)
                const tw = p.measureText(.body, main_label);
                const icon_space: f32 = if (opts.icon != null) 16.0 else 0.0;
                const total_w = icon_space + tw;
                const start_x = r.left + @max(6.0, (btn_w - total_w) * 0.5);
                if (opts.icon) |ic| {
                    const ic_col = opts.icon_color orelse fg;
                    if (self.has_canvas) {
                        self.drawIcon(ic, Rect.xywh(start_x - 2.0, r.top + (opts.h - 16.0) * 0.5, 16.0, 16.0), ic_col);
                    }
                }
                p.drawText(.body, main_label, start_x + icon_space, baseline_y, fg);
            } else {
                // Full-width action button: leading icon + left-aligned label + right-aligned keycap pill
                var text_x = r.left + 10.0;
                if (opts.icon) |ic| {
                    const ic_col = opts.icon_color orelse fg;
                    if (self.has_canvas) {
                        self.drawIcon(ic, Rect.xywh(r.left + 7.0, r.top + (opts.h - 16.0) * 0.5, 16.0, 16.0), ic_col);
                    }
                    text_x = r.left + 26.0;
                }
                p.drawText(.body, main_label, text_x, baseline_y, fg);

                if (keycap.len > 0) {
                    const kw = p.measureText(.mono, keycap);
                    const pill_w = kw + 10.0;
                    const pill_h: f32 = @min(16.0, opts.h - 6.0);
                    const pill_r = Rect.xywh(r.right - pill_w - 6.0, r.top + (opts.h - pill_h) * 0.5, pill_w, pill_h);
                    p.fillRect(pill_r, Color.argb(140, 20, 21, 23), 3.5);
                    p.strokeRect(pill_r, if (hovered) Color.rgb(88, 92, 98) else self.theme.border_subtle, 1.0, 3.5);
                    p.drawText(.mono, keycap, pill_r.left + 5.0, pill_r.top + pill_h * 0.76, if (hovered) self.theme.text_primary else self.theme.text_muted);
                }
            }
        }

        if (clicked) {
            if (self.reconciler != null) {
                self.notifyStateChanged();
                self.markDirty(r);
            } else {
                self.invalidateWindow();
            }
        }
        return clicked;
    }

    /// Auto-ID sidebar tab button (supports `"Title##id"` or `uic.scopedId(i)` in loops).
    pub fn tab(self: *Context, raw_label: []const u8, selected: bool) bool {
        const resolved = self.resolveIdAndLabel(raw_label);
        const r = self.nextRect(0, self.ux.tab_h);
        const native_mode = self.useNativeForControl(r);
        const clicked = self.pollClickControl(resolved.wid, r, native_mode);
        const vhash = reconciler_mod.hashValueFields(.{
            resolved.display,
            selected,
            self.hot_id == resolved.wid,
            self.theme.bg_card,
            self.theme.accent_hover,
            self.theme.text_primary,
        });

        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(resolved.wid, r, vhash);
        }

        if (native_mode and self.pass == .input) {
            self.emitNativeWidget((graphics.NativeWidgetDesc{
                .wid = resolved.wid,
                .kind = .button,
                .variant = @backingInt(graphics.NativeButtonVariant.tab),
                .font_role = .body,
                .font_size = self.font_sizes.body,
                .flags = .{ .selected = selected, .in_overlay = self.in_overlay },
                .bounds = r,
                .clip_rect = self.activeClipRect(),
                .corner_radius = self.ux.card_radius,
                .bg_color = if (selected) Color.withAlpha(self.theme.accent, 52) else Color.transparent,
                .fg_color = if (selected) self.theme.text_primary else self.theme.text_muted,
                .border_color = self.theme.text_muted,
                .accent_color = self.theme.accent_hover,
                .z_order = if (self.in_overlay) 1 else 0,
                .visual_hash = vhash,
            }).withText(resolved.display));
        }

        if (!native_mode and self.shouldPaint(r)) {
            const p = self.painter();
            const hovered = (self.hot_id == resolved.wid);
            if (selected or hovered) {
                p.fillRect(r, if (selected) self.theme.bg_card else self.theme.control_bg, self.ux.card_radius);
            }

            if (selected) {
                const bar = Rect.xywh(r.left + 4, r.top + 8, 3.5, (r.bottom - r.top) - 16);
                p.fillRect(bar, self.theme.accent_hover, 2);
            }

            p.drawText(.body, resolved.display, r.left + 16, r.top + 23, if (selected) self.theme.text_primary else self.theme.text_muted);
        }

        if (clicked) {
            if (self.reconciler != null) {
                self.notifyStateChanged();
                self.markDirty(r);
            } else {
                self.invalidateWindow();
            }
        }
        return clicked;
    }

    /// macOS Source-List sidebar item with rounded selection pill and optional trailing count badge.
    pub fn sidebarItem(self: *Context, raw_label: []const u8, badge_text: []const u8, selected: bool) bool {
        const resolved = self.resolveIdAndLabel(raw_label);
        const r = self.nextRect(0, 28.0);
        const native_mode = self.useNativeForControl(r);
        const clicked = self.pollClickControl(resolved.wid, r, native_mode);
        const is_dark = Color.getR(self.theme.bg_canvas) < 128;
        const sel_bg = Color.withAlpha(self.theme.accent, if (is_dark) @as(u8, 64) else @as(u8, 36));
        const fg = if (selected) (if (is_dark) self.theme.text_primary else self.theme.accent) else self.theme.text_primary;
        const vhash = reconciler_mod.hashValueFields(.{
            resolved.display,
            badge_text,
            selected,
            self.hot_id == resolved.wid,
            sel_bg,
            fg,
            self.theme.text_muted,
        });

        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(resolved.wid, r, vhash);
        }

        if (native_mode and self.pass == .input) {
            self.emitNativeWidget((graphics.NativeWidgetDesc{
                .wid = resolved.wid,
                .kind = .button,
                .variant = @backingInt(graphics.NativeButtonVariant.tab),
                .font_role = if (selected) .body_bold else .body,
                .font_size = self.font_sizes.body,
                .flags = .{ .selected = selected, .in_overlay = self.in_overlay },
                .bounds = r,
                .clip_rect = self.activeClipRect(),
                .corner_radius = 6.0,
                .bg_color = sel_bg,
                .fg_color = fg,
                .border_color = self.theme.text_muted,
                .accent_color = self.theme.accent,
                .z_order = if (self.in_overlay) 1 else 0,
                .visual_hash = vhash,
            }).withText(resolved.display).withAuxText(badge_text));
        }

        if (!native_mode and self.shouldPaint(r)) {
            const p = self.painter();
            const hovered = (self.hot_id == resolved.wid);
            if (selected) {
                p.fillRect(r, sel_bg, 6.0);
            } else if (hovered) {
                p.fillRect(r, Color.withAlpha(self.theme.text_primary, 16), 6.0);
            }
            p.drawText(if (selected) .body_bold else .body, resolved.display, r.left + 10.0, r.top + 19.0, fg);
            if (badge_text.len > 0) {
                const bw = self.measureTextRole(.mono, badge_text);
                p.drawText(.mono, badge_text, r.right - bw - 10.0, r.top + 18.5, self.theme.text_muted);
            }
        }

        if (clicked) {
            if (self.reconciler != null) {
                self.notifyStateChanged();
                self.markDirty(r);
            } else {
                self.invalidateWindow();
            }
        }
        return clicked;
    }

    /// Auto-ID toggle switch (supports `"Label##id"`).
    pub fn checkbox(self: *Context, raw_label: []const u8, value: *bool) bool {
        const resolved = self.resolveIdAndLabel(raw_label);
        const r = self.nextRect(0, self.ux.toggle_h);
        const native_mode = self.useNativeForControl(r);

        var changed = false;
        if (native_mode) {
            if (self.pass == .input) {
                if (self.platform_ctx) |pctx| {
                    if (pctx.consumeNativeEvent(resolved.wid, .toggled)) |ev| {
                        if (ev.bool_val != value.*) {
                            value.* = ev.bool_val;
                            changed = true;
                        }
                    } else if (!pctx.native_mouse_captured and self.trackInteraction(resolved.wid, r, r)) {
                        value.* = !value.*;
                        changed = true;
                    }
                } else if (self.trackInteraction(resolved.wid, r, r)) {
                    value.* = !value.*;
                    changed = true;
                }
            }
        } else {
            const clicked = self.trackInteraction(resolved.wid, r, r);
            if (self.pass == .input and clicked) {
                value.* = !value.*;
                changed = true;
            }
        }

        if (self.pass == .input and changed) {
            if (self.reconciler != null) {
                self.notifyStateChanged();
                self.markDirty(r);
            } else {
                self.invalidateWindow();
            }
        }

        const vhash = reconciler_mod.hashValueFields(.{
            resolved.display,
            value.*,
            self.hot_id == resolved.wid,
            self.theme.accent,
            self.theme.text_primary,
        });
        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(resolved.wid, r, vhash);
        }

        if (native_mode and self.pass == .input) {
            self.emitNativeWidget((graphics.NativeWidgetDesc{
                .wid = resolved.wid,
                .kind = .toggle,
                .font_role = .body,
                .font_size = self.font_sizes.body,
                .flags = .{ .in_overlay = self.in_overlay },
                .bounds = r,
                .clip_rect = self.activeClipRect(),
                .fg_color = self.theme.text_primary,
                .accent_color = self.theme.accent,
                .bool_val = value.*,
                .z_order = if (self.in_overlay) 1 else 0,
                .visual_hash = vhash,
            }).withText(resolved.display));
        }

        if (!native_mode and self.shouldPaint(r)) {
            const p = self.painter();
            p.drawText(.body, resolved.display, r.left, r.top + 20, self.theme.text_primary);

            const pill_w = self.ux.toggle_pill_w;
            const pill_h = self.ux.toggle_pill_h;
            const pill_x = r.right - pill_w;
            const pill_y = r.top + 4;
            const pill_rect = Rect.xywh(pill_x, pill_y, pill_w, pill_h);

            p.fillRect(pill_rect, if (value.*) self.theme.accent else self.theme.control_bg, pill_h * 0.5);

            const knob_x = if (value.*) pill_x + pill_w - 11 else pill_x + 11;
            const knob_y = pill_y + pill_h * 0.5;
            p.fillCircle(knob_x, knob_y, 8.0, Color.white);
        }

        return changed;
    }

    /// Auto-ID slider control (supports `"Label##id"`).
    pub fn sliderFloat(self: *Context, raw_label: []const u8, value: *f32, min_val: f32, max_val: f32) bool {
        const resolved = self.resolveIdAndLabel(raw_label);
        const r = self.nextRect(0, self.ux.slider_h);
        const native_mode = self.useNativeForControl(r);

        const track_y = r.top + 34;
        const track_left = r.left + 6;
        const track_right = r.right - 6;
        const track_w = @max(1.0, track_right - track_left);
        const hit_rect = Rect.ltrb(r.left, r.top + 18, r.right, r.bottom);

        var changed = false;
        if (native_mode) {
            if (self.pass == .input) {
                if (self.platform_ctx) |pctx| {
                    if (pctx.consumeNativeEvent(resolved.wid, .value_changed)) |ev| {
                        const clamped = std.math.clamp(ev.float_val, min_val, max_val);
                        if (clamped != value.*) {
                            value.* = clamped;
                            changed = true;
                        }
                    } else if (!pctx.native_mouse_captured) {
                        _ = self.trackInteraction(resolved.wid, hit_rect, r);
                        if (self.active_id == resolved.wid and self.mouse_down) {
                            const norm = std.math.clamp((self.mouse_x - track_left) / track_w, 0.0, 1.0);
                            const new_val = min_val + norm * (max_val - min_val);
                            if (new_val != value.*) {
                                value.* = new_val;
                                changed = true;
                            }
                        }
                    }
                }
            }
        } else {
            _ = self.trackInteraction(resolved.wid, hit_rect, r);
            if (self.pass == .input and self.active_id == resolved.wid and self.mouse_down) {
                const norm = std.math.clamp((self.mouse_x - track_left) / track_w, 0.0, 1.0);
                const new_val = min_val + norm * (max_val - min_val);
                if (new_val != value.*) {
                    value.* = new_val;
                    changed = true;
                }
            }
        }

        if (self.pass == .input and changed) {
            if (self.reconciler != null) {
                self.notifyStateChanged();
                self.markDirty(Rect.outset(r, 4.0, 4.0));
            } else {
                self.invalidateWindow();
            }
        }

        const vhash = reconciler_mod.hashValueFields(.{
            resolved.display,
            value.*,
            min_val,
            max_val,
            self.hot_id == resolved.wid,
            self.active_id == resolved.wid and self.mouse_down,
            self.theme.accent,
        });
        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(resolved.wid, Rect.outset(r, 4.0, 4.0), vhash);
        }

        const val_str = self.fmt("{d:.2}", .{value.*});
        if (native_mode and self.pass == .input) {
            self.emitNativeWidget((graphics.NativeWidgetDesc{
                .wid = resolved.wid,
                .kind = .slider,
                .font_role = .body,
                .font_size = self.font_sizes.body,
                .flags = .{ .in_overlay = self.in_overlay },
                .bounds = r,
                .clip_rect = self.activeClipRect(),
                .fg_color = self.theme.text_primary,
                .border_color = self.theme.text_muted,
                .accent_color = self.theme.accent,
                .float_val = value.*,
                .min_val = min_val,
                .max_val = max_val,
                .z_order = if (self.in_overlay) 1 else 0,
                .visual_hash = vhash,
            }).withText(resolved.display).withAuxText(val_str));
        }

        if (!native_mode and self.shouldPaint(r)) {
            const p = self.painter();
            const norm = std.math.clamp((value.* - min_val) / (max_val - min_val), 0.0, 1.0);
            const thumb_x = track_left + norm * track_w;

            p.drawText(.body, resolved.display, r.left, r.top + 15, self.theme.text_primary);

            const val_w = p.measureText(.mono, val_str);
            p.drawText(.mono, val_str, r.right - val_w, r.top + 15, self.theme.text_muted);

            p.fillRect(Rect.xywh(track_left, track_y - 3, track_w, 6), self.theme.control_bg, 3);
            p.fillRect(Rect.xywh(track_left, track_y - 3, thumb_x - track_left, 6), self.theme.accent, 3);

            const is_dragging = (self.active_id == resolved.wid and self.mouse_down);
            const hovered = (self.hot_id == resolved.wid);
            p.fillCircle(thumb_x, track_y, if (is_dragging) 8.5 else 7.0, if (is_dragging or hovered) self.theme.accent_hover else Color.white);
        }

        return changed;
    }

    /// Renders a unified cross-platform window titlebar with fullscreen/OS-aware insets
    /// (`88pt` macOS traffic-light clearance, Windows caption controls, touch safe areas),
    /// app icon badge, window title, and right-aligned status badges.
    pub fn titlebar(self: *Context, title_text: []const u8, badges: []const BadgeSpec) void {
        const is_fs = if (self.platform_ctx) |p| p.is_fullscreen else false;
        const insets = SafeAreaInsets.fromContext(self.platform_ctx);
        const is_macos = (builtin.os.tag == .macos);
        const is_windows = (builtin.os.tag == .windows);
        const left_pad: f32 = if (is_macos and !is_fs) 88.0 else 16.0 + insets.left;
        const win_cap_reserve: f32 = if (is_windows and !is_fs) WindowsCaptionTotalWidth else 0.0;
        const bar_h = effectiveTitlebarHeight(self.platform_ctx, 46.0, 46.0);

        var bar = self.row(.{
            .h = .pixels(bar_h),
            .padding = Padding{
                .left = left_pad,
                .top = 11.0 + insets.top,
                .right = 16.0 + insets.right + win_cap_reserve,
                .bottom = 11.0,
            },
            .gap = 10,
            .bg_color = Color.rgb(15, 20, 32),
        });
        defer bar.end();

        _ = self.windowsCaptionButtonsIfNeeded(bar.rect, bar_h - 1.0);

        const title_w = self.measureTextRole(.title, title_text);
        const title_r = self.nextRect(title_w + 28.0, 24.0);
        const title_wid = self.structuralAutoWid(0x7171_EBA8);
        const title_vhash = reconciler_mod.hashValueFields(.{ title_text, self.theme.accent, self.theme.text_primary });
        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(title_wid, title_r, title_vhash);
        }
        const native_surface = self.useNativeForSurface(title_r);
        if (native_surface and self.pass == .input) {
            const clip = self.activeClipRect();
            self.emitNativeWidget(.{
                .wid = title_wid ^ 0x1C04_0001,
                .kind = .panel,
                .flags = .{ .in_overlay = self.in_overlay },
                .bounds = Rect.xywh(title_r.left, title_r.top + 5.0, 14.0, 14.0),
                .clip_rect = clip,
                .corner_radius = 4.0,
                .bg_color = self.theme.accent,
                .z_order = if (self.in_overlay) 1 else 0,
                .visual_hash = title_vhash,
            });
            self.emitNativeWidget((graphics.NativeWidgetDesc{
                .wid = title_wid,
                .kind = .label,
                .font_role = .title,
                .font_size = self.font_sizes.title,
                .flags = .{ .in_overlay = self.in_overlay },
                .bounds = Rect.ltrb(title_r.left + 22.0, title_r.top, title_r.right, title_r.bottom),
                .clip_rect = clip,
                .fg_color = self.theme.text_primary,
                .z_order = if (self.in_overlay) 1 else 0,
                .visual_hash = title_vhash,
            }).withText(title_text));
        }
        if (!native_surface and self.shouldPaint(title_r)) {
            const p = self.painter();
            p.fillRect(Rect.xywh(title_r.left, title_r.top + 5.0, 14.0, 14.0), self.theme.accent, 4.0);
            p.drawText(.title, title_text, title_r.left + 22.0, title_r.top + 17.5, self.theme.text_primary);
        }

        // Compute total width of right-aligned badges so `fillSpacer` right-aligns them accurately
        var total_badges_w: f32 = 0;
        for (badges, 0..) |b, idx| {
            total_badges_w += self.measureTextRole(.mono, b.text) + 20.0;
            if (idx + 1 < badges.len) total_badges_w += 10.0;
        }
        self.fillSpacer(total_badges_w);

        for (badges) |b| {
            const bg = b.bg_color orelse (if (b.accent) Color.argb(45, 99, 102, 241) else self.theme.bg_card);
            const fg = b.text_color orelse (if (b.accent) Color.rgb(165, 180, 252) else self.theme.text_muted);
            self.badge(b.text, bg, fg);
        }
    }

    /// Renders an interactive centered search / command center pill inside a titlebar or toolbar.
    /// Returns `true` when clicked.
    pub fn searchPill(
        self: *Context,
        raw_label: []const u8,
        display_text: []const u8,
        active: bool,
        pill_rect: c.sk_rect_t,
        clip_rect: c.sk_rect_t,
    ) bool {
        const resolved = self.resolveIdAndLabel(raw_label);
        const native_surface = self.useNativeForSurface(pill_rect);
        const clicked = self.pollClickControl(resolved.wid, pill_rect, native_surface);
        const pill_hovered = (self.hot_id == resolved.wid);
        const vhash = hashValueFields(.{ display_text, active, pill_hovered, self.theme.accent, self.theme.control_bg, self.theme.control_hover, self.theme.text_primary });
        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(resolved.wid, pill_rect, vhash);
        }

        if (native_surface and self.pass == .input) {
            const bg_col = if (active or pill_hovered)
                self.theme.control_hover
            else
                self.theme.control_bg;
            const fg_col = if (pill_hovered or active) self.theme.text_primary else self.theme.text_muted;
            self.emitNativeWidget((graphics.NativeWidgetDesc{
                .wid = resolved.wid,
                .kind = .button,
                .variant = @backingInt(graphics.NativeButtonVariant.toolbar),
                .font_role = .body,
                .font_size = 12.5,
                .flags = .{ .selected = active, .borderless = true, .in_overlay = self.in_overlay },
                .icon_id = @backingInt(Icon.search) + 1,
                .bounds = pill_rect,
                .clip_rect = self.activeClipRect(),
                .corner_radius = 6.0,
                .border_width = 1.0,
                .bg_color = bg_col,
                .fg_color = fg_col,
                .border_color = if (active) self.theme.accent else self.theme.border_subtle,
                .z_order = if (self.in_overlay) 1 else 0,
                .visual_hash = vhash,
            }).withText(display_text));
        }

        if (!native_surface and self.shouldPaint(clip_rect)) {
            self.paint.setStyle(.fill);
            self.paint.setColor(if (active or pill_hovered)
                Color.rgb(45, 46, 48)
            else
                Color.rgb(38, 39, 41));
            self.canvas.drawRoundRect(pill_rect, 5.0, 5.0, self.paint);

            self.paint.setStyle(.stroke);
            self.paint.setStrokeWidth(1.0);
            self.paint.setColor(if (active)
                self.theme.accent
            else
                Color.rgb(56, 58, 61));
            self.canvas.drawRoundRect(pill_rect, 5.0, 5.0, self.paint);

            const pill_w = pill_rect.right - pill_rect.left;
            const pill_h = pill_rect.bottom - pill_rect.top;
            const tw = self.measureTextCached(self.font_body, display_text);
            const total_w = 18.0 + tw;
            const content_x = pill_rect.left + @max(8.0, (pill_w - total_w) * 0.5);
            const fg = if (pill_hovered or active) self.theme.text_primary else Color.rgb(185, 188, 194);
            self.drawIcon(.search, Rect.xywh(content_x, pill_rect.top + (pill_h - 14.0) * 0.5 - 1.0, 14.0, 14.0), fg);
            self.paint.setStyle(.fill);
            self.paint.setColor(fg);
            self.drawTextCached(
                self.font_body,
                display_text,
                content_x + 18.0,
                pill_rect.top + pill_h * 0.67,
            );
        }

        if (clicked) {
            if (self.reconciler != null) {
                self.notifyStateChanged();
                self.markDirty(clip_rect);
            } else {
                self.invalidateWindow();
            }
        }
        return clicked;
    }

    /// Renders a horizontal document tab (with active top highlight bar, right separator, and colored dot).
    pub fn documentTab(self: *Context, raw_label: []const u8, active: bool, dot_color: ?u32) bool {
        return self.documentTabEx(raw_label, active, dot_color, false).clicked;
    }

    /// Renders a horizontal document tab with an optional interactive close (`×`) button.
    pub fn documentTabEx(
        self: *Context,
        raw_label: []const u8,
        active: bool,
        dot_color: ?u32,
        closable: bool,
    ) DocumentTabResult {
        const resolved = self.resolveIdAndLabel(raw_label);
        const text_w = self.measureTextCached(self.font_body, resolved.display);
        const extra_w: f32 = if (closable) 62.0 else 46.0;
        const r = self.nextRect(text_w + extra_w, 34.0);

        const close_wid = resolved.wid ^ 0x9E37_79B9_7F4A_7C15;
        const is_touch = self.isTouchMode();
        const close_rect = Rect.xywh(r.right - 23.0, r.top + 9.0, 16.0, 16.0);
        const close_hit_rect = if (is_touch) Rect.xywh(r.right - 27.0, r.top + 5.0, 24.0, 24.0) else close_rect;

        var closed = false;
        var clicked = false;

        if (closable) {
            closed = self.trackInteraction(close_wid, close_hit_rect, r);
        }
        if (!closed and !(closable and self.isHovered(close_hit_rect))) {
            clicked = self.trackInteraction(resolved.wid, r, r);
        }
        if (self.pass == .input and self.reconciler != null) {
            const hovered = self.isHovered(r);
            const close_hovered = closable and self.isHovered(close_hit_rect);
            self.recordReconcilerWidget(
                resolved.wid,
                r,
                hashValueFields(.{ resolved.display, active, dot_color, closable, hovered, close_hovered, self.hot_id == resolved.wid }),
            );
        }

        if (self.shouldPaint(r)) {
            const tab_hovered = (self.hot_id == resolved.wid or self.hot_id == close_wid);
            const close_hovered = (self.hot_id == close_wid);

            self.paint.setStyle(.fill);
            self.paint.setColor(if (active) self.theme.bg_canvas else if (tab_hovered) self.theme.control_bg else self.theme.bg_panel);
            self.canvas.drawRect(r, self.paint);

            if (active) {
                self.paint.setColor(self.theme.accent);
                self.canvas.drawRect(Rect.xywh(r.left, r.top, r.right - r.left, 2.0), self.paint);
            }

            self.paint.setColor(self.theme.border_subtle);
            self.canvas.drawRect(Rect.xywh(r.right - 1.0, r.top + 6.0, 1.0, 22.0), self.paint);

            self.paint.setColor(dot_color orelse Color.rgb(251, 191, 36));
            self.canvas.drawCircle(r.left + 14.0, r.top + 17.0, 3.5, self.paint);

            self.paint.setColor(if (active) self.theme.text_primary else self.theme.text_muted);
            self.drawTextCached(self.font_body, resolved.display, r.left + 24.0, r.top + 21.5);

            if (closable and (active or tab_hovered or is_touch)) {
                if (close_hovered) {
                    self.paint.setStyle(.fill);
                    self.paint.setColor(self.theme.control_hover);
                    self.canvas.drawRoundRect(close_rect, 3.5, 3.5, self.paint);
                }
                self.paint.setStyle(.stroke);
                self.paint.setStrokeWidth(1.3);
                self.paint.setColor(if (close_hovered) self.theme.text_primary else self.theme.text_muted);
                const cx = (close_rect.left + close_rect.right) * 0.5;
                const cy = (close_rect.top + close_rect.bottom) * 0.5;
                const d: f32 = 3.2;
                self.canvas.drawLine(cx - d, cy - d, cx + d, cy + d, self.paint);
                self.canvas.drawLine(cx + d, cy - d, cx - d, cy + d, self.paint);
            }
        }

        if (clicked or closed) {
            if (self.reconciler != null) {
                self.notifyStateChanged();
                self.markDirty(r);
            } else {
                self.invalidateWindow();
            }
        }
        return .{ .clicked = clicked, .closed = closed, .wid = resolved.wid, .rect = r };
    }

    /// Renders an interactive vertical or horizontal splitter sash handle between panes.
    /// Dragging the sash updates `value.*` (width or height/ratio) and returns `true`.
    pub fn splitterSash(
        self: *Context,
        raw_label: []const u8,
        vertical_line: bool,
        length: f32,
    ) struct { dragging: bool, hovered: bool, rect: c.sk_rect_t } {
        const resolved = self.resolveIdAndLabel(raw_label);
        const r = if (vertical_line)
            self.nextRect(5.0, length)
        else
            self.nextRect(0.0, 5.0);

        const hit_pad: f32 = if (self.isTouchMode()) 12.0 else 3.0;
        const hit_r = if (vertical_line)
            Rect.ltrb(r.left - hit_pad, r.top, r.right + hit_pad, r.bottom)
        else
            Rect.ltrb(r.left, r.top - hit_pad, r.right, r.bottom + hit_pad);

        _ = self.trackInteraction(resolved.wid, hit_r, r);
        const is_dragging = (self.active_id == resolved.wid and self.mouse_down);
        const is_hovered = (self.hot_id == resolved.wid or is_dragging);

        if (self.pass == .input) {
            if (self.platform_ctx) |pctx| {
                const mid_x = (hit_r.left + hit_r.right) * 0.5;
                const mid_y = (hit_r.top + hit_r.bottom) * 0.5;
                if (!self.isBlockedByOverlay(mid_x, mid_y)) {
                    pctx.registerSashHitRect(.{
                        .left = hit_r.left,
                        .top = hit_r.top,
                        .right = hit_r.right,
                        .bottom = hit_r.bottom,
                    });
                }
            }
            if (is_hovered) {
                self.setCursor(if (vertical_line) .resize_ew else .resize_ns);
            }
            if (is_dragging and self.reconciler == null) {
                self.invalidateWindow();
            }
            self.recordReconcilerWidget(
                resolved.wid,
                r,
                reconciler_mod.hashValueFields(.{
                    vertical_line,
                    self.hot_id == resolved.wid,
                    is_dragging,
                    self.isTouchMode(),
                    self.theme.accent,
                    self.theme.bg_panel,
                }),
            );
            if (self.useNativeForSurface(r)) {
                const col: u32 = if (is_dragging)
                    self.theme.accent
                else if (is_hovered)
                    self.theme.accent_hover
                else
                    self.theme.border_subtle;
                const line_t: f32 = if (is_dragging) 3.0 else if (is_hovered) 2.0 else 1.0;
                const vis_r = if (vertical_line) blk: {
                    const cx = @floor((r.left + r.right - line_t) * 0.5);
                    break :blk Rect.xywh(cx, r.top, line_t, @max(0.0, r.bottom - r.top));
                } else blk: {
                    const cy = @floor((r.top + r.bottom - line_t) * 0.5);
                    break :blk Rect.xywh(r.left, cy, @max(0.0, r.right - r.left), line_t);
                };
                self.emitNativeWidget(.{
                    .wid = resolved.wid,
                    .kind = .divider,
                    .flags = .{ .in_overlay = self.in_overlay },
                    .bounds = vis_r,
                    .clip_rect = self.activeClipRect(),
                    .bg_color = col,
                    .z_order = if (self.in_overlay) 2 else 1,
                    .visual_hash = reconciler_mod.hashValueFields(.{ vis_r, col }),
                });
            }
        }

        if (!self.useNativeForSurface(r) and self.shouldPaint(r)) {
            self.paint.setStyle(.fill);
            self.paint.setColor(self.theme.bg_panel);
            self.canvas.drawRect(r, self.paint);

            if (vertical_line) {
                const cx = @floor((r.left + r.right) * 0.5);
                const line_w: f32 = if (is_hovered) 2.0 else 1.0;
                self.paint.setColor(if (is_dragging)
                    self.theme.accent
                else if (is_hovered)
                    self.theme.accent_hover
                else
                    self.theme.border_subtle);
                self.canvas.drawRect(Rect.xywh(cx, r.top, line_w, r.bottom - r.top), self.paint);
                if (self.isTouchMode() and (r.bottom - r.top) >= 24.0) {
                    const cy = (r.top + r.bottom) * 0.5;
                    self.paint.setColor(if (is_dragging) self.theme.accent else Color.argb(140, 148, 163, 184));
                    self.canvas.drawRoundRect(Rect.xywh(cx - 1.0, cy - 10.0, 3.0, 20.0), 1.5, 1.5, self.paint);
                }
            } else {
                const cy = @floor((r.top + r.bottom) * 0.5);
                const line_h: f32 = if (is_hovered) 2.0 else 1.0;
                self.paint.setColor(if (is_dragging)
                    self.theme.accent
                else if (is_hovered)
                    self.theme.accent_hover
                else
                    self.theme.border_subtle);
                self.canvas.drawRect(Rect.xywh(r.left, cy, r.right - r.left, line_h), self.paint);
                if (self.isTouchMode() and (r.right - r.left) >= 24.0) {
                    const cx = (r.left + r.right) * 0.5;
                    self.paint.setColor(if (is_dragging) self.theme.accent else Color.argb(140, 148, 163, 184));
                    self.canvas.drawRoundRect(Rect.xywh(cx - 10.0, cy - 1.0, 20.0, 3.0), 1.5, 1.5, self.paint);
                }
            }
        }

        return .{ .dragging = is_dragging, .hovered = is_hovered, .rect = r };
    }

    /// Sets the desired OS mouse cursor shape for the current frame.
    pub fn setCursor(self: *Context, shape: CursorShape) void {
        if (self.platform_ctx) |pctx| {
            pctx.cursor_shape = shape;
        }
    }

    /// Checks whether a keyboard shortcut (`Shortcut`) was pressed during the current `.input` pass,
    /// automatically invalidating the window when matched.
    pub fn shortcut(self: *Context, spec: Shortcut) bool {
        if (self.pass != .input) return false;
        const apple_os = command_registry_mod.isAppleOs();
        for (self.key_events) |kev| {
            if (command_registry_mod.contextShortcutMatchesEvent(spec, kev, apple_os)) {
                self.invalidateWindow();
                return true;
            }
        }
        return false;
    }

    /// Renders a vector icon button (`Icon`) with optional active left indicator bar and hover highlight.
    pub fn iconButton(self: *Context, raw_label: []const u8, icon: Icon, opts: IconButtonOptions) bool {
        const resolved = self.resolveIdAndLabel(raw_label);
        const r = self.nextRect(opts.w, opts.h);
        const native_surface = self.useNativeForSurface(r);
        const clicked = self.pollClickControl(resolved.wid, r, native_surface);
        const hovered = (self.hot_id == resolved.wid);
        const is_pressed = (self.active_id == resolved.wid and self.mouse_down);
        const vhash = reconciler_mod.hashValueFields(.{
            icon,
            opts.active,
            opts.show_active_bar,
            opts.accent_color,
            hovered,
            is_pressed,
            self.theme.text_primary,
            self.theme.text_muted,
        });

        if (self.pass == .input) {
            if (self.reconciler != null) {
                self.recordReconcilerWidget(resolved.wid, r, vhash);
            }
            if (native_surface) {
                const clip = self.activeClipRect();
                const z: u32 = if (self.in_overlay) 1 else 0;
                const btn_w = r.right - r.left;
                const btn_h = r.bottom - r.top;
                const inset_x: f32 = if (btn_w <= 26.0) 1.5 else 4.0;
                const inset_y: f32 = if (btn_h <= 26.0) 1.5 else 3.0;
                const pill = Rect.xywh(
                    r.left + inset_x,
                    r.top + inset_y,
                    @max(8.0, btn_w - inset_x * 2.0),
                    @max(8.0, btn_h - inset_y * 2.0),
                );
                const icon_pt: f32 = if (btn_h <= 26.0) @min(14.0, @max(11.0, btn_h * 0.56)) else 15.0;
                const bg_col = if (is_pressed)
                    self.theme.control_hover
                else if (opts.active and opts.show_active_bar)
                    Color.argb(38, 128, 140, 158)
                else if (opts.active)
                    Color.argb(60, 0, 127, 212)
                else if (hovered)
                    self.theme.control_bg
                else
                    Color.transparent;
                const fg = if (opts.active)
                    (opts.accent_color orelse self.theme.text_primary)
                else if (hovered)
                    self.theme.text_primary
                else
                    self.theme.text_muted;
                self.emitNativeWidget(.{
                    .wid = resolved.wid,
                    .kind = .button,
                    .variant = @backingInt(graphics.NativeButtonVariant.toolbar),
                    .font_role = .body,
                    .font_size = icon_pt,
                    .flags = .{ .selected = opts.active, .borderless = true, .in_overlay = self.in_overlay },
                    .icon_id = @backingInt(icon) + 1,
                    .bounds = pill,
                    .clip_rect = clip,
                    .corner_radius = 6.0,
                    .bg_color = bg_col,
                    .fg_color = fg,
                    .z_order = z,
                    .visual_hash = vhash,
                });
                if (opts.show_active_bar and opts.active) {
                    self.emitNativeWidget(.{
                        .wid = resolved.wid ^ 0x1C04_BA80,
                        .kind = .panel,
                        .flags = .{ .in_overlay = self.in_overlay },
                        .bounds = Rect.xywh(r.left, r.top + 5.0, 2.0, opts.h - 10.0),
                        .clip_rect = clip,
                        .bg_color = opts.accent_color orelse self.theme.accent,
                        .z_order = z,
                        .visual_hash = vhash,
                    });
                }
            }
        }

        if (!native_surface and self.shouldPaint(r)) {
            const accent = opts.accent_color orelse self.theme.accent_hover;

            if (hovered or opts.active) {
                const btn_w = r.right - r.left;
                const btn_h = r.bottom - r.top;
                const inset_x: f32 = if (btn_w <= 26.0) 1.5 else 4.0;
                const inset_y: f32 = if (btn_h <= 26.0) 1.5 else 3.0;
                const pill = Rect.xywh(
                    r.left + inset_x,
                    r.top + inset_y,
                    @max(8.0, btn_w - inset_x * 2.0),
                    @max(8.0, btn_h - inset_y * 2.0),
                );
                self.paint.setStyle(.fill);
                self.paint.setColor(if (is_pressed)
                    self.theme.control_hover
                else if (opts.active and opts.show_active_bar)
                    Color.argb(28, 255, 255, 255)
                else if (opts.active)
                    Color.argb(55, 0, 127, 212)
                else
                    self.theme.control_bg);
                self.canvas.drawRoundRect(pill, 6.0, 6.0, self.paint);
            }

            if (opts.show_active_bar and opts.active) {
                self.paint.setStyle(.fill);
                self.paint.setColor(opts.accent_color orelse self.theme.text_primary);
                self.canvas.drawRect(Rect.xywh(r.left, r.top + 5.0, 2.0, opts.h - 10.0), self.paint);
            }
            _ = accent;

            const fg = if (opts.active)
                (opts.accent_color orelse self.theme.text_primary)
            else if (hovered)
                self.theme.text_primary
            else
                self.theme.text_muted;
            self.drawIcon(icon, r, fg);
        }

        if (clicked) {
            if (self.reconciler != null) {
                self.notifyStateChanged();
                self.markDirty(r);
            } else {
                self.invalidateWindow();
            }
        }
        return clicked;
    }

    /// Renders a compact borderless toolbar icon button (e.g., Debug Play, Pause, Step Over, Step Into, Step Out, Restart, Stop, Gear, Console).
    pub fn toolbarIconBtn(
        self: *Context,
        raw_label: []const u8,
        icon: Icon,
        w: f32,
        h: f32,
        enabled: bool,
        color_override: ?u32,
    ) bool {
        const resolved = self.resolveIdAndLabel(raw_label);
        const r = self.nextRect(w, h);
        const native_surface = self.useNativeForSurface(r);
        const clicked = if (enabled) self.pollClickControl(resolved.wid, r, native_surface) else false;
        const hovered = enabled and (self.hot_id == resolved.wid);
        const is_pressed = enabled and (self.active_id == resolved.wid and self.mouse_down);
        const vhash = reconciler_mod.hashValueFields(.{ icon, enabled, color_override, hovered, is_pressed });

        if (self.pass == .input) {
            if (self.reconciler != null) {
                self.recordReconcilerWidget(resolved.wid, r, vhash);
            }
            if (native_surface) {
                const fg = if (!enabled)
                    Color.rgb(86, 94, 108)
                else if (color_override) |col|
                    col
                else if (hovered)
                    self.theme.text_primary
                else
                    self.theme.text_muted;
                self.emitNativeWidget(.{
                    .wid = resolved.wid,
                    .kind = .button,
                    .variant = @backingInt(graphics.NativeButtonVariant.toolbar),
                    .font_role = .body,
                    .font_size = 13.0,
                    .flags = .{ .enabled = enabled, .borderless = true, .in_overlay = self.in_overlay },
                    .icon_id = @backingInt(icon) + 1,
                    .bounds = r,
                    .clip_rect = self.activeClipRect(),
                    .corner_radius = 4.0,
                    .bg_color = if (hovered) Color.argb(55, 148, 163, 184) else Color.transparent,
                    .fg_color = fg,
                    .z_order = if (self.in_overlay) 1 else 0,
                    .visual_hash = vhash,
                });
            }
        }

        if (!native_surface and self.shouldPaint(r)) {
            if (hovered) {
                self.paint.setStyle(.fill);
                self.paint.setColor(if (is_pressed) Color.argb(95, 100, 116, 139) else Color.argb(55, 148, 163, 184));
                self.canvas.drawRoundRect(r, 4.0, 4.0, self.paint);
            }

            const fg = if (!enabled)
                Color.rgb(86, 94, 108)
            else if (color_override) |col|
                col
            else if (hovered)
                self.theme.text_primary
            else
                Color.rgb(176, 186, 198);

            self.drawIcon(icon, r, fg);
        }

        if (clicked) {
            if (self.reconciler != null) {
                self.notifyStateChanged();
                self.markDirty(r);
            } else {
                self.invalidateWindow();
            }
        }
        return clicked;
    }

    /// Renders a VS Code-style configuration dropdown selector box with a right-aligned chevron (`⌄`) and focus/active border.
    pub fn dropdownSelect(
        self: *Context,
        raw_label: []const u8,
        display_text: []const u8,
        w: f32,
        h: f32,
        active_border: bool,
    ) bool {
        const resolved = self.resolveIdAndLabel(raw_label);
        const resolved_w = if (w <= 0) @max(60.0, self.availableWidth() + w) else w;
        const r = self.nextRect(resolved_w, h);
        self.last_dropdown_rect = r;
        const native_mode = self.useNativeForControl(r);
        const clicked = self.pollClickControl(resolved.wid, r, native_mode);
        const vhash = reconciler_mod.hashValueFields(.{
            display_text,
            active_border,
            self.hot_id == resolved.wid,
            self.theme.accent,
        });

        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(resolved.wid, r, vhash);
        }

        if (native_mode and self.pass == .input) {
            self.emitNativeWidget((graphics.NativeWidgetDesc{
                .wid = resolved.wid,
                .kind = .dropdown,
                .font_role = .body,
                .font_size = self.font_sizes.body,
                .flags = .{ .selected = active_border, .in_overlay = self.in_overlay },
                .bounds = r,
                .clip_rect = self.activeClipRect(),
                .corner_radius = 3.5,
                .bg_color = self.theme.control_bg,
                .fg_color = self.theme.text_primary,
                .border_color = if (active_border) self.theme.accent else Color.rgb(58, 60, 64),
                .accent_color = self.theme.accent,
                .z_order = if (self.in_overlay) 1 else 0,
                .visual_hash = vhash,
            }).withText(display_text));
        }

        if (!native_mode and self.shouldPaint(r)) {
            const p = self.painter();
            const hovered = (self.hot_id == resolved.wid);

            p.fillRect(r, if (hovered) self.theme.control_hover else self.theme.control_bg, 3.5);
            p.strokeRect(r, if (active_border or hovered) self.theme.accent else Color.rgb(58, 60, 64), 1.1, 3.5);

            {
                const save_cnt = p.save();
                defer p.restoreToCount(save_cnt);
                p.clipRect(Rect.ltrb(r.left + 4.0, r.top, r.right - 22.0, r.bottom));

                const avail_w = @max(12.0, (r.right - 24.0) - (r.left + 8.0));
                const disp = if (self.has_skia_fonts) elideTextToWidth(self, self.font_body, display_text, avail_w) else display_text;
                p.drawText(.body, disp, r.left + 8.0, r.top + h * 0.67, self.theme.text_primary);
            }

            const chev_r = Rect.xywh(r.right - 20.0, r.top + (h - 16.0) * 0.5, 16.0, 16.0);
            if (self.has_canvas) {
                self.drawIcon(.chevron_down, chev_r, if (hovered) self.theme.text_primary else self.theme.text_muted);
            } else {
                p.drawText(.mono, "v", chev_r.left + 4.0, r.top + h * 0.67, if (hovered) self.theme.text_primary else self.theme.text_muted);
            }
        }

        if (clicked) {
            if (self.reconciler != null) {
                self.notifyStateChanged();
                self.markDirty(r);
            } else {
                self.invalidateWindow();
            }
        }
        return clicked;
    }

    /// Cross-backend option selector that displays `options[selected_idx.*]` in a `dropdownSelect`
    /// and cycles through `options` when clicked.
    pub fn selectOption(
        self: *Context,
        raw_label: []const u8,
        selected_idx: *usize,
        options: []const []const u8,
    ) bool {
        if (options.len == 0) return false;
        if (selected_idx.* >= options.len) selected_idx.* = 0;
        const cur_text = options[selected_idx.*];
        if (self.dropdownSelect(raw_label, cur_text, 0, self.ux.dropdown_h, false)) {
            selected_idx.* = (selected_idx.* + 1) % options.len;
            return true;
        }
        return false;
    }

    /// Reserves a floating dropdown overlay rectangle anchored directly beneath the last `dropdownSelect`
    /// widget, blocks hover/click events from reaching underlying widgets covered by the menu during
    /// `Pass.input`, and returns `true` if the user clicked outside the dropdown or pressed `Escape`.
    pub fn reserveDropdownOverlay(self: *Context, height: f32) bool {
        const top = &self.stack[self.stack_len - 1];
        const left = top.content_bounds.left;
        const right = top.content_bounds.right;
        const w = @max(120.0, right - left);
        const y = self.last_dropdown_rect.bottom + 4.0;
        const menu_rect = Rect.xywh(left, y, w, @max(24.0, height));
        self.dropdown_overlay_rect = menu_rect;
        self.setBlockingOverlay(menu_rect);

        if (self.pass == .input) {
            self.markDirty(Rect.outset(menu_rect, 8.0, 8.0));
            for (self.key_events) |kev| {
                if (kev.key == .escape) {
                    self.invalidateWindow();
                    return true;
                }
            }
            if (self.clickedOutside(&.{ self.last_dropdown_rect, menu_rect })) {
                self.invalidateWindow();
                return true;
            }
        }
        return false;
    }

    /// Begins painting and laying out the reserved floating dropdown menu overlay on top of prior content.
    pub fn beginDropdownOverlay(self: *Context) OverlayGuard {
        const top = &self.stack[self.stack_len - 1];
        const fallback = Rect.xywh(
            top.content_bounds.left,
            self.last_dropdown_rect.bottom + 4.0,
            @max(120.0, top.content_bounds.right - top.content_bounds.left),
            96.0,
        );
        const rect = self.dropdown_overlay_rect orelse fallback;
        return self.overlayBox(rect, .{
            .direction = .column,
            .padding = Padding.xy(6, 6),
            .gap = 4,
            .bg_color = self.theme.bg_panel,
            .border_color = Color.rgb(58, 60, 64),
            .border_width = 1.0,
            .corner_radius = 6.0,
        });
    }

    /// Ends a floating dropdown menu overlay started with `beginDropdownOverlay`.
    pub fn endDropdownOverlay(self: *Context) void {
        if (self.stack_len > 1) {
            self.stack_len -= 1;
        }
        self.in_overlay = false;
        self.setBlockingOverlay(null);
    }

    /// Draws a crisp Skia vector `Icon` centered inside `r`.
    pub fn drawIcon(self: *Context, icon: Icon, r: c.sk_rect_t, color: u32) void {
        icons_mod.drawIcon(self, icon, r, color);
    }

    /// Renders a horizontal (left/right) or vertical (top/bottom) resizable split container
    /// with an interactive 5pt splitter sash that automatically updates `ratio.*` (`min_ratio..max_ratio`).
    pub fn splitPanes(
        self: *Context,
        sash_label: []const u8,
        vertical_stack: bool,
        height: f32,
        ratio: *f32,
        min_ratio: f32,
        max_ratio: f32,
        ctx_arg: anytype,
        comptime buildPaneFn: anytype,
    ) void {
        var box_guard = self.box(.{
            .direction = if (vertical_stack) .column else .row,
            .h = .pixels(height),
            .gap = 0,
        });
        defer box_guard.end();

        const rect = box_guard.rect;
        const avail_w = rect.right - rect.left;
        const avail_h = rect.bottom - rect.top;
        const r_clamped = std.math.clamp(ratio.*, min_ratio, max_ratio);

        const pane0_w: Size = if (!vertical_stack) .pixels(@floor((avail_w - 5.0) * r_clamped)) else .fill;
        const pane0_h: f32 = if (vertical_stack) @floor((avail_h - 5.0) * r_clamped) else height;
        buildPaneFn(ctx_arg, 0, pane0_w, pane0_h);

        const sash = self.splitterSash(
            sash_label,
            !vertical_stack,
            if (vertical_stack) avail_w else height,
        );
        if (self.pass == .input and sash.dragging) {
            const new_r = if (vertical_stack)
                (self.mouse_y - rect.top) / @max(1.0, avail_h)
            else
                (self.mouse_x - rect.left) / @max(1.0, avail_w);
            ratio.* = std.math.clamp(new_r, min_ratio, max_ratio);
            self.invalidateWindow();
        }

        const pane1_w: Size = .fill;
        const pane1_h: f32 = if (vertical_stack) @max(1.0, avail_h - 5.0 - pane0_h) else height;
        buildPaneFn(ctx_arg, 1, pane1_w, pane1_h);
    }

    /// Renders a compact panel header tab (with bottom underline bar when active).
    pub fn panelTab(self: *Context, raw_label: []const u8, active: bool) bool {
        return self.panelTabWithBadge(raw_label, active, 0);
    }

    /// Renders a compact panel header tab with an optional circular count badge (when `badge_count > 0`).
    pub fn panelTabWithBadge(self: *Context, raw_label: []const u8, active: bool, badge_count: usize) bool {
        const resolved = self.resolveIdAndLabel(raw_label);
        const text_w = self.measureTextRole(.body, resolved.display);
        const badge_str = if (badge_count > 0) self.fmt("{d}", .{badge_count}) else "";
        const badge_w: f32 = if (badge_count > 0) @max(16.0, self.measureTextRole(.mono, badge_str) + 8.0) else 0.0;
        const tab_w = text_w + 16.0 + (if (badge_count > 0) badge_w + 5.0 else 0.0);
        const r = self.nextRect(tab_w, 24.0);
        const native_surface = self.useNativeForSurface(r);
        const clicked = self.pollClickControl(resolved.wid, r, native_surface);
        const hovered = (self.hot_id == resolved.wid);
        const vhash = reconciler_mod.hashValueFields(.{
            resolved.display,
            active,
            badge_count,
            hovered,
            self.theme.accent,
            self.theme.text_primary,
        });

        if (self.pass == .input) {
            if (self.reconciler != null) {
                self.recordReconcilerWidget(resolved.wid, r, vhash);
            }
            if (native_surface) {
                const clip = self.activeClipRect();
                const z: u32 = if (self.in_overlay) 1 else 0;
                const full_lbl = if (badge_count > 0) self.fmt("{s} ({d})", .{ resolved.display, badge_count }) else resolved.display;
                self.emitNativeWidget((graphics.NativeWidgetDesc{
                    .wid = resolved.wid,
                    .kind = .button,
                    .variant = @backingInt(graphics.NativeButtonVariant.toolbar),
                    .font_role = if (active) .body_bold else .body,
                    .font_size = 12.5,
                    .flags = .{ .selected = active, .borderless = true, .in_overlay = self.in_overlay },
                    .bounds = r,
                    .clip_rect = clip,
                    .corner_radius = 4.0,
                    .bg_color = if (hovered) self.theme.control_bg else Color.transparent,
                    .fg_color = if (active or hovered) self.theme.text_primary else self.theme.text_muted,
                    .z_order = z,
                    .visual_hash = vhash,
                }).withText(full_lbl));
                if (active) {
                    self.emitNativeWidget(.{
                        .wid = resolved.wid ^ 0x9A4E_17AB,
                        .kind = .panel,
                        .flags = .{ .in_overlay = self.in_overlay },
                        .bounds = Rect.xywh(r.left + 6.0, r.bottom - 2.0, @max(4.0, (r.right - r.left) - 12.0), 2.0),
                        .clip_rect = clip,
                        .bg_color = self.theme.accent,
                        .z_order = z,
                        .visual_hash = vhash,
                    });
                }
            }
        }

        if (!native_surface and self.shouldPaint(r)) {
            self.paint.setStyle(.fill);
            self.paint.setColor(if (active or hovered) self.theme.text_primary else self.theme.text_muted);
            self.drawTextCached(self.font_body, resolved.display, r.left + 8.0, r.top + 16.5);

            if (badge_count > 0) {
                const bx = r.left + 8.0 + text_w + 5.0;
                const by = r.top + 4.0;
                const bh: f32 = 15.0;
                self.paint.setStyle(.fill);
                self.paint.setColor(self.theme.accent);
                self.canvas.drawRoundRect(Rect.xywh(bx, by, badge_w, bh), bh * 0.5, bh * 0.5, self.paint);
                const btw = self.measureTextCached(self.font_mono, badge_str);
                self.paint.setColor(Color.white);
                self.drawTextCached(self.font_mono, badge_str, bx + (badge_w - btw) * 0.5, r.top + 15.0);
            }

            if (active) {
                self.paint.setStyle(.fill);
                self.paint.setColor(self.theme.accent);
                self.canvas.drawRect(Rect.xywh(r.left + 6.0, r.bottom - 1.5, (r.right - r.left) - 12.0, 1.5), self.paint);
            }
        }

        if (clicked) {
            if (self.reconciler != null) {
                self.notifyStateChanged();
                self.markDirty(r);
            } else {
                self.invalidateWindow();
            }
        }
        return clicked;
    }

    /// Renders an interactive splitter sash and automatically updates `size_val.*` within `[min_size, max_size]`.
    pub fn resizableSash(
        self: *Context,
        raw_label: []const u8,
        vertical_line: bool,
        length: f32,
        size_val: *f32,
        min_size: f32,
        max_size: f32,
        anchor_pos: f32,
        invert: bool,
    ) bool {
        const sash = self.splitterSash(raw_label, vertical_line, length);
        if (self.pass == .input and sash.dragging) {
            const mouse_pos = if (vertical_line) self.mouse_x else self.mouse_y;
            const raw_delta = if (invert) anchor_pos - mouse_pos else mouse_pos - anchor_pos;
            const clamped = std.math.clamp(raw_delta, min_size, max_size);
            if (clamped != size_val.*) {
                size_val.* = clamped;
                if (self.reconciler != null) {
                    self.notifyStateChanged();
                    self.markDirty(sash.rect);
                } else {
                    self.invalidateWindow();
                }
                return true;
            }
        }
        return false;
    }

    /// Renders a subtle pill/chip button with hover, active, and optional bordered states (e.g. model/mode selectors or toolbar pills).
    pub fn chip(self: *Context, raw_label: []const u8, opts: ChipOptions) bool {
        const resolved = self.resolveIdAndLabel(raw_label);
        const role: graphics.FontRole = if (opts.mono) .mono else .body;
        const font = if (opts.mono) self.font_mono else self.font_body;
        const icon_w: f32 = if (opts.icon != null) (if (resolved.display.len > 0) 18.0 else 16.0) else 0.0;
        var cached_tw: ?f32 = null;
        const chip_w = opts.w orelse blk: {
            const tw = if (resolved.display.len > 0) self.measureTextRole(role, resolved.display) else 0.0;
            cached_tw = tw;
            break :blk std.math.clamp(tw + icon_w + opts.pad_x * 2.0, opts.min_w, opts.max_w);
        };
        const r = self.nextRect(chip_w, opts.h);
        const native_surface = self.useNativeForSurface(r);
        const clicked = self.pollClickControl(resolved.wid, r, native_surface);
        const hovered = (self.hot_id == resolved.wid);
        const vhash = reconciler_mod.hashValueFields(.{
            resolved.display,
            opts.active,
            opts.bordered,
            opts.icon,
            opts.mono,
            hovered,
            self.isTouchMode(),
            self.theme.accent,
            self.theme.text_primary,
        });

        if (self.pass == .input) {
            if (self.reconciler != null) {
                self.recordReconcilerWidget(resolved.wid, r, vhash);
            }
            if (native_surface) {
                const bg = if (opts.active)
                    (if (hovered) self.theme.control_hover else self.theme.control_bg)
                else if (hovered)
                    Color.withAlpha(self.theme.control_hover, 160)
                else if (opts.bordered)
                    Color.withAlpha(self.theme.control_bg, 110)
                else
                    Color.transparent;
                const fg = if (hovered or opts.active) self.theme.text_primary else self.theme.text_muted;
                self.emitNativeWidget((graphics.NativeWidgetDesc{
                    .wid = resolved.wid,
                    .kind = .button,
                    .variant = @backingInt(graphics.NativeButtonVariant.toolbar),
                    .font_role = role,
                    .font_size = 11.5,
                    .flags = .{ .selected = opts.active, .borderless = true, .in_overlay = self.in_overlay },
                    .icon_id = if (opts.icon) |ic| @backingInt(ic) + 1 else 0,
                    .bounds = r,
                    .clip_rect = self.activeClipRect(),
                    .corner_radius = opts.h * 0.45,
                    .border_width = if (opts.bordered or opts.active) 1.0 else 0.0,
                    .bg_color = bg,
                    .fg_color = fg,
                    .border_color = if (opts.active) self.theme.accent else self.theme.border_subtle,
                    .z_order = if (self.in_overlay) 1 else 0,
                    .visual_hash = vhash,
                }).withText(resolved.display));
            }
        }

        if (!native_surface and self.shouldPaint(r)) {
            const tw = cached_tw orelse (if (resolved.display.len > 0) self.measureTextCached(font, resolved.display) else 0.0);
            const is_touch_keycap = (self.isTouchMode() and opts.bordered);
            const radius = if (is_touch_keycap) @min(8.0, opts.h * 0.35) else opts.h * 0.45;

            if (hovered or opts.active or opts.bordered) {
                self.paint.setStyle(.fill);
                const bg = if (is_touch_keycap)
                    (if (opts.active)
                        Color.withAlpha(self.theme.accent_hover, 42)
                    else if (hovered)
                        self.theme.control_hover
                    else
                        self.theme.control_bg)
                else if (opts.active)
                    (if (hovered) self.theme.control_hover else self.theme.control_bg)
                else if (hovered)
                    Color.withAlpha(self.theme.control_hover, 160)
                else
                    Color.withAlpha(self.theme.control_bg, 110);
                self.paint.setColor(bg);
                self.canvas.drawRoundRect(r, radius, radius, self.paint);
            }

            if (opts.bordered) {
                self.paint.setStyle(.stroke);
                self.paint.setStrokeWidth(1.0);
                self.paint.setColor(if (is_touch_keycap)
                    (if (opts.active) self.theme.accent else if (hovered) Color.rgb(92, 95, 102) else Color.rgb(66, 68, 74))
                else if (hovered)
                    Color.rgb(78, 81, 86)
                else
                    Color.rgb(54, 56, 60));
                self.canvas.drawRoundRect(r, radius, radius, self.paint);
            }

            const total_content_w = tw + icon_w;
            const tx = r.left + @max(6.0, ((r.right - r.left) - total_content_w) * 0.5);
            const ty = r.top + opts.h * 0.65;
            const fg = if (hovered or opts.active)
                self.theme.text_primary
            else if (is_touch_keycap)
                self.theme.text_primary
            else
                self.theme.text_muted;

            const save_cnt = self.canvas.save();
            defer self.canvas.restoreToCount(save_cnt);
            self.canvas.clipRect(Rect.ltrb(r.left + 4.0, r.top, r.right - 4.0, r.bottom), .intersect, false);

            if (opts.icon) |ic| {
                if (resolved.display.len == 0) {
                    const ic_r = Rect.xywh((r.left + r.right - 16.0) * 0.5, (r.top + r.bottom - 16.0) * 0.5, 16.0, 16.0);
                    self.drawIcon(ic, ic_r, fg);
                } else {
                    const ic_r = Rect.xywh(tx, r.top + (opts.h - 15.0) * 0.5, 15.0, 15.0);
                    self.drawIcon(ic, ic_r, fg);
                }
            }

            if (resolved.display.len > 0) {
                self.paint.setStyle(.fill);
                self.paint.setColor(fg);
                self.drawTextCached(font, resolved.display, if (opts.icon != null) tx + 18.0 else tx, ty);
            }
        }

        if (clicked) {
            if (self.reconciler != null) {
                self.notifyStateChanged();
                self.markDirty(r);
            } else {
                self.invalidateWindow();
            }
        }
        return clicked;
    }

    /// Renders a selectable single-line popover/dropdown menu item with a leading checkmark when `selected`.
    pub fn menuItem(
        self: *Context,
        raw_label: []const u8,
        selected: bool,
    ) bool {
        const resolved = self.resolveIdAndLabel(raw_label);
        const r = self.nextRect(0, 26.0);
        const clicked = self.trackInteraction(resolved.wid, r, r);

        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(
                resolved.wid,
                r,
                reconciler_mod.hashValueFields(.{
                    resolved.display,
                    selected,
                    self.hot_id == resolved.wid,
                    self.theme.accent_hover,
                }),
            );
        }

        if (self.shouldPaint(r)) {
            const hovered = (self.hot_id == resolved.wid);
            if (hovered or selected) {
                self.paint.setStyle(.fill);
                self.paint.setColor(if (hovered) self.theme.control_bg else Color.withAlpha(self.theme.accent_hover, 40));
                self.canvas.drawRoundRect(r, 5.0, 5.0, self.paint);
            }

            const save_cnt = self.canvas.save();
            defer self.canvas.restoreToCount(save_cnt);
            self.canvas.clipRect(Rect.ltrb(r.left + 6.0, r.top, r.right - 6.0, r.bottom), .intersect, false);

            const by = r.top + 17.5;
            self.paint.setStyle(.fill);
            if (selected) {
                self.paint.setColor(self.theme.accent_hover);
                self.drawTextCached(self.font_body, "✓", r.left + 8.0, by);
            }

            self.paint.setColor(if (selected or hovered) Color.rgb(242, 244, 248) else Color.rgb(192, 196, 203));
            self.drawTextCached(self.font_body, resolved.display, r.left + 24.0, by);
        }

        if (clicked) {
            if (self.reconciler != null) {
                self.notifyStateChanged();
                self.markDirty(r);
            } else {
                self.invalidateWindow();
            }
        }
        return clicked;
    }

    /// Renders a two-line popover/dropdown menu item with title, subtitle description, and right-aligned selection checkmark.
    pub fn menuItemWithSubtitle(
        self: *Context,
        raw_id: []const u8,
        title: []const u8,
        subtitle: []const u8,
        selected: bool,
    ) bool {
        const resolved = self.resolveIdAndLabel(raw_id);
        const r = self.nextRect(0, 42.0);
        const clicked = self.trackInteraction(resolved.wid, r, r);

        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(
                resolved.wid,
                r,
                reconciler_mod.hashValueFields(.{
                    title,
                    subtitle,
                    selected,
                    self.hot_id == resolved.wid,
                    self.theme.accent_hover,
                }),
            );
        }

        if (self.shouldPaint(r)) {
            const hovered = (self.hot_id == resolved.wid);
            if (selected or hovered) {
                self.paint.setStyle(.fill);
                self.paint.setColor(if (hovered) self.theme.control_bg else Color.withAlpha(self.theme.accent_hover, 32));
                self.canvas.drawRoundRect(r, 6.0, 6.0, self.paint);
            }

            self.paint.setStyle(.fill);
            self.paint.setColor(if (selected) Color.rgb(242, 244, 248) else self.theme.text_primary);
            self.drawTextCached(self.font_body, title, r.left + 10.0, r.top + 16.5);

            self.paint.setColor(self.theme.text_muted);
            self.drawTextCached(self.font_mono, subtitle, r.left + 10.0, r.top + 33.0);

            if (selected) {
                self.paint.setColor(self.theme.accent_hover);
                self.drawTextCached(self.font_mono, "✓", r.right - 20.0, r.top + 24.0);
            }
        }

        if (clicked) {
            if (self.reconciler != null) {
                self.notifyStateChanged();
                self.markDirty(r);
            } else {
                self.invalidateWindow();
            }
        }
        return clicked;
    }

    /// Renders a circular action button (`↑` send or `■` stop/busy square) with enabled/busy states.
    pub fn circularActionButton(self: *Context, raw_label: []const u8, busy: bool, enabled: bool) bool {
        const resolved = self.resolveIdAndLabel(raw_label);
        const r = self.nextRect(24.0, 24.0);
        const clicked = self.trackInteraction(resolved.wid, r, r);

        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(
                resolved.wid,
                r,
                reconciler_mod.hashValueFields(.{
                    busy,
                    enabled,
                    self.hot_id == resolved.wid,
                    self.theme.danger,
                    self.theme.text_primary,
                }),
            );
        }

        if (self.shouldPaint(r)) {
            const hovered = (self.hot_id == resolved.wid);
            const cx = (r.left + r.right) * 0.5;
            const cy = (r.top + r.bottom) * 0.5;

            self.paint.setStyle(.fill);
            if (busy) {
                self.paint.setColor(if (hovered) self.theme.danger else Color.withAlpha(self.theme.danger, 45));
                self.canvas.drawCircle(cx, cy, 11.0, self.paint);
                self.paint.setColor(if (hovered) Color.white else self.theme.danger);
                self.canvas.drawRoundRect(Rect.xywh(cx - 3.5, cy - 3.5, 7.0, 7.0), 1.5, 1.5, self.paint);
            } else {
                self.paint.setColor(if (!enabled)
                    self.theme.control_bg
                else if (hovered)
                    Color.rgb(255, 255, 255)
                else
                    self.theme.text_primary);
                self.canvas.drawCircle(cx, cy, 11.0, self.paint);

                self.paint.setStyle(.stroke);
                self.paint.setStrokeWidth(1.6);
                self.paint.setColor(if (!enabled) self.theme.text_muted else self.theme.bg_canvas);
                self.canvas.drawLine(cx, cy + 4.5, cx, cy - 4.5, self.paint);
                self.canvas.drawLine(cx - 3.5, cy - 1.0, cx, cy - 4.5, self.paint);
                self.canvas.drawLine(cx + 3.5, cy - 1.0, cx, cy - 4.5, self.paint);
            }
        }

        if (clicked) {
            if (self.reconciler != null) {
                self.notifyStateChanged();
                self.markDirty(r);
            } else {
                self.invalidateWindow();
            }
        }
        return clicked;
    }

    /// Renders a status/alert banner with severity styling (`.info`, `.warning`, `.err`).
    pub fn banner(self: *Context, text: []const u8, severity: BannerSeverity) void {
        const r = self.nextRect(0, 28.0);
        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(
                self.structuralAutoWid(0xBA44_E801),
                r,
                reconciler_mod.hashValueFields(.{ text, severity, self.theme.danger, self.theme.warning, self.theme.accent_hover }),
            );
        }
        if (!self.shouldPaint(r)) return;

        const save_c = self.canvas.save();
        defer self.canvas.restoreToCount(save_c);
        self.canvas.clipRect(r, .intersect, false);

        const bg = switch (severity) {
            .err => Color.withAlpha(self.theme.danger, 32),
            .warning => Color.withAlpha(self.theme.warning, 32),
            .info => Color.withAlpha(self.theme.accent_hover, 32),
        };
        const border = switch (severity) {
            .err => Color.withAlpha(self.theme.danger, 95),
            .warning => Color.withAlpha(self.theme.warning, 95),
            .info => Color.withAlpha(self.theme.accent_hover, 95),
        };
        const fg = switch (severity) {
            .err => Color.rgb(255, 130, 130),
            .warning => Color.rgb(235, 195, 65),
            .info => Color.rgb(125, 195, 255),
        };

        self.paint.setStyle(.fill);
        self.paint.setColor(bg);
        self.canvas.drawRoundRect(r, 6.0, 6.0, self.paint);

        self.paint.setStyle(.stroke);
        self.paint.setStrokeWidth(1.0);
        self.paint.setColor(border);
        self.canvas.drawRoundRect(r, 6.0, 6.0, self.paint);

        self.paint.setStyle(.fill);
        self.paint.setColor(fg);
        self.drawTextCached(self.font_mono, text, r.left + 10.0, r.top + 18.0);
    }

    /// Renders a multi-line auto-wrapping status/alert banner that works across both native
    /// and Skia backends and sizes itself automatically to fit all wrapped lines.
    pub fn wrappedBanner(self: *Context, text: []const u8, severity: BannerSeverity) void {
        if (text.len == 0) return;
        const max_w = @max(40.0, self.availableWidth() - 20.0);
        const lines = self.wrapText(self.font_mono, text, max_w);
        if (lines.len == 0) return;

        const accent = switch (severity) {
            .err => self.theme.danger,
            .warning => self.theme.warning,
            .info => self.theme.accent_hover,
        };
        const h: f32 = @as(f32, @floatFromInt(lines.len)) * self.ux.label_h +
            @as(f32, @floatFromInt(lines.len - 1)) * 2.0 + 8.0;

        var box_g = self.column(.{
            .w = .fill,
            .h = .pixels(h),
            .padding = Padding.xy(10, 4),
            .gap = 2,
            .bg_color = Color.withAlpha(accent, 24),
        });
        defer box_g.end();

        for (lines) |line| {
            self.monoLabel(line, accent);
        }
    }

    /// Renders a structured list or tree item with optional tree indentation guides (`indent_level`),
    /// icon badge, primary label, and right-aligned metadata.
    pub fn listItem(self: *Context, opts: ListItemOptions) bool {
        return self.listItemEx(opts).clicked;
    }

    /// Renders a structured list or tree item with optional hover inline action buttons (`action_label`,
    /// `secondary_action_label`) and colored right-aligned status metadata (`meta`, `meta_color`).
    pub fn listItemEx(self: *Context, opts: ListItemOptions) ListItemResult {
        const resolved = self.resolveIdAndLabel(opts.label);
        const r = self.nextRect(0, opts.height);
        const native_surface = self.useNativeForSurface(r);

        if (self.pass == .input) {
            var vh = std.hash.Fnv1a_64.init();
            const sel_byte: u8 = @intFromBool(opts.selected);
            const touch_byte: u8 = @intFromBool(self.isTouchMode());
            const indent_u64: u64 = @intCast(opts.indent_level);
            const meta_col: u32 = opts.meta_color orelse 0;
            const icon_col: u32 = opts.icon_color orelse 0;
            const icon_bg: u32 = opts.icon_bg orelse 0;
            const text_col: u32 = opts.text_color orelse 0;
            vh.update(&.{ sel_byte, touch_byte });
            vh.update(std.mem.asBytes(&indent_u64));
            vh.update(std.mem.asBytes(&meta_col));
            vh.update(std.mem.asBytes(&icon_col));
            vh.update(std.mem.asBytes(&icon_bg));
            vh.update(std.mem.asBytes(&text_col));
            vh.update(resolved.display);
            vh.update("\x00");
            vh.update(opts.meta);
            vh.update("\x00");
            vh.update(opts.icon_text);
            self.trackVisualState(resolved.wid, vh.final(), r);
        }

        const has_act1 = (opts.action_label.len > 0);
        const has_act2 = (opts.secondary_action_label.len > 0);
        const act1_wid = resolved.wid ^ 0xA11C_7101_5EED;
        const act2_wid = resolved.wid ^ 0xA22C_7202_9EED;

        const should_paint = self.shouldPaint(r);
        const row_hovered = if (self.pass == .input) self.isHovered(r) else false;
        const need_action_geom = (has_act1 or has_act2) and
            (native_surface or should_paint or row_hovered or (self.isTouchMode() and opts.selected) or
                self.prev_hot_id == act1_wid or self.prev_active_id == act1_wid or
                self.prev_hot_id == act2_wid or self.prev_active_id == act2_wid);

        const indent_px: f32 = @as(f32, @floatFromInt(opts.indent_level)) * 14.0;
        const label_role: graphics.FontRole = if (opts.mono_label) .mono else .body;
        const label_font = if (opts.mono_label) self.font_mono else self.font_body;
        var icon_tw: f32 = 0.0;
        var badge_slot_w: f32 = 0.0;
        var text_x = r.left + indent_px + 8.0;
        if (opts.icon_text.len > 0 and (native_surface or should_paint or need_action_geom or opts.meta.len > 0)) {
            icon_tw = self.measureTextRole(.mono, opts.icon_text);
            if (opts.icon_bg != null) {
                badge_slot_w = @max(14.0, icon_tw + 6.0);
                text_x = r.left + indent_px + 6.0 + badge_slot_w + 5.0;
            } else {
                badge_slot_w = @max(13.0, icon_tw);
                text_x = r.left + indent_px + 6.0 + badge_slot_w + 5.0;
            }
        } else if (opts.icon_text.len > 0) {
            text_x = r.left + indent_px + 24.0;
        }

        const btn_size: f32 = 17.0;
        const act1_tw: f32 = if (has_act1 and (native_surface or should_paint or need_action_geom))
            self.measureTextRole(.mono, opts.action_label)
        else
            0.0;
        const act2_tw: f32 = if (has_act2 and (native_surface or should_paint or need_action_geom))
            self.measureTextRole(.mono, opts.secondary_action_label)
        else
            0.0;
        const act1_w: f32 = if (has_act1) @max(btn_size, act1_tw + 10.0) else 0.0;
        const act2_w: f32 = if (has_act2) @max(btn_size, act2_tw + 10.0) else 0.0;
        const actions_reserve: f32 = (if (has_act1) act1_w + 8.0 else 0.0) + (if (has_act2) act2_w + 4.0 else 0.0);

        var display_meta: []const u8 = "";
        var disp_meta_w: f32 = 0.0;
        var show_meta = false;
        if (opts.meta.len > 0 and (native_surface or should_paint or need_action_geom)) {
            const raw_meta_w = self.measureTextRole(.mono, opts.meta);
            const label_w = if (resolved.display.len > 0) self.measureTextRole(label_role, resolved.display) else 0.0;
            const row_inner_w = @max(0.0, (r.right - 8.0 - actions_reserve) - text_x);
            const min_label_w = @min(92.0, row_inner_w * 0.45);
            const used_label_w = @min(label_w, min_label_w);
            const max_meta_w = @max(0.0, row_inner_w - used_label_w - 12.0);
            if (raw_meta_w <= max_meta_w) {
                display_meta = opts.meta;
                disp_meta_w = raw_meta_w;
                show_meta = true;
            } else if (max_meta_w >= 44.0) {
                display_meta = leftElideTextToWidth(self, self.font_mono, opts.meta, max_meta_w);
                if (display_meta.len > 0) {
                    disp_meta_w = self.measureTextRole(.mono, display_meta);
                    show_meta = true;
                }
            }
        }
        const meta_reserve: f32 = if (show_meta) disp_meta_w + 14.0 else 6.0;
        const btn_y = r.top + (opts.height - btn_size) * 0.5;
        const act1_rect = Rect.xywh(r.right - 6.0 - act1_w, btn_y, act1_w, btn_size);
        const act2_rect = Rect.xywh(act1_rect.left - act2_w - 4.0, btn_y, act2_w, btn_size);

        var res = ListItemResult{};
        if (need_action_geom) {
            if (has_act1) {
                res.action_clicked = self.pollClickControl(act1_wid, act1_rect, native_surface);
            }
            if (has_act2) {
                res.secondary_action_clicked = self.pollClickControl(act2_wid, act2_rect, native_surface);
            }
        }
        const over_actions = need_action_geom and (self.active_id != resolved.wid) and
            ((has_act1 and self.isHovered(act1_rect)) or (has_act2 and self.isHovered(act2_rect)));
        const row_hit_rect = if (native_surface and need_action_geom)
            Rect.ltrb(r.left, r.top, @max(r.left + 20.0, (if (has_act2) act2_rect.left else act1_rect.left) - 2.0), r.bottom)
        else
            r;
        if (!res.action_clicked and !res.secondary_action_clicked and !over_actions) {
            res.clicked = self.pollClickControl(resolved.wid, row_hit_rect, native_surface);
            if (self.pass == .input and self.right_mouse_pressed and row_hovered) {
                res.right_clicked = true;
                self.markDirty(r);
                if (self.reconciler != null) self.notifyStateChanged();
            }
        }

        const vhash = reconciler_mod.hashValueFields(.{
            opts.selected,
            self.hot_id == resolved.wid,
            self.hot_id == act1_wid,
            self.hot_id == act2_wid,
            self.isTouchMode(),
            opts.indent_level,
            opts.meta_color,
            opts.icon_color,
            opts.icon_bg,
            opts.text_color,
            opts.mono_label,
            resolved.display,
            opts.meta,
            opts.icon_text,
            opts.action_label,
            opts.secondary_action_label,
            self.theme.accent,
        });

        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(resolved.wid, r, vhash);
        }

        if (native_surface and self.pass == .input) {
            const hovered = (self.hot_id == resolved.wid or self.hot_id == act1_wid or self.hot_id == act2_wid);
            const clip = self.activeClipRect();
            const z: u32 = if (self.in_overlay) 1 else 0;
            const row_bg = if (opts.selected)
                Color.withAlpha(self.theme.accent, 42)
            else if (hovered)
                self.theme.control_bg
            else
                Color.transparent;
            const row_fg = opts.text_color orelse (if (opts.selected or hovered) self.theme.text_primary else self.theme.text_muted);

            const actions_left_n = if (has_act2)
                act2_rect.left - 3.0
            else if (has_act1)
                act1_rect.left - 3.0
            else
                r.right;
            const native_meta_x = if (has_act1 or has_act2)
                actions_left_n - disp_meta_w - 6.0
            else
                r.right - disp_meta_w - 8.0;
            const emit_native_meta = show_meta and (has_act1 or has_act2) and (native_meta_x > text_x + 40.0);
            const main_right = if (emit_native_meta)
                native_meta_x - 6.0
            else
                actions_left_n;
            const main_left = r.left;
            const text_left_pad = @max(8.0, text_x - r.left);
            const disp_native_lbl = elideTextToWidth(self, label_font, resolved.display, @max(12.0, main_right - text_x - 6.0));
            self.emitNativeWidget((graphics.NativeWidgetDesc{
                .wid = resolved.wid,
                .kind = .button,
                .variant = @backingInt(graphics.NativeButtonVariant.tab),
                .font_role = label_role,
                .font_size = if (opts.mono_label) 11.5 else 12.5,
                .flags = .{ .selected = opts.selected, .in_overlay = self.in_overlay },
                .bounds = Rect.ltrb(main_left, r.top, @max(main_left + 12.0, main_right), r.bottom),
                .clip_rect = clip,
                .corner_radius = 4.0,
                .border_width = if (opts.selected) 1.0 else 0.0,
                .bg_color = row_bg,
                .fg_color = row_fg,
                .border_color = opts.meta_color orelse self.theme.text_muted,
                .accent_color = if (opts.selected) self.theme.accent else Color.transparent,
                .float_val = text_left_pad,
                .z_order = z,
                .visual_hash = vhash,
            }).withText(disp_native_lbl).withAuxText(if (show_meta and !has_act1 and !has_act2) display_meta else ""));

            if (opts.icon_text.len > 0) {
                const badge_h: f32 = if (opts.icon_bg != null) 14.0 else 16.0;
                const badge_r = Rect.xywh(r.left + indent_px + 6.0, r.top + (opts.height - badge_h) * 0.5, badge_slot_w, badge_h);
                self.emitNativeWidget((graphics.NativeWidgetDesc{
                    .wid = resolved.wid ^ 0x1C04_7E87,
                    .kind = .label,
                    .font_role = .mono,
                    .font_size = 10.5,
                    .flags = .{ .is_badge = (opts.icon_bg != null), .in_overlay = self.in_overlay },
                    .bounds = badge_r,
                    .clip_rect = clip,
                    .corner_radius = 3.0,
                    .bg_color = opts.icon_bg orelse Color.transparent,
                    .fg_color = opts.icon_color orelse self.theme.accent_hover,
                    .z_order = z,
                    .visual_hash = vhash,
                }).withText(opts.icon_text));
            }

            if (has_act2) {
                const a2_hov = (self.hot_id == act2_wid);
                self.emitNativeWidget((graphics.NativeWidgetDesc{
                    .wid = act2_wid,
                    .kind = .button,
                    .variant = @backingInt(graphics.NativeButtonVariant.toolbar),
                    .font_role = .mono,
                    .font_size = 11.0,
                    .flags = .{ .borderless = true, .in_overlay = self.in_overlay },
                    .bounds = act2_rect,
                    .clip_rect = clip,
                    .corner_radius = 3.5,
                    .bg_color = if (a2_hov) self.theme.control_hover else Color.withAlpha(self.theme.control_bg, 160),
                    .fg_color = if (a2_hov) self.theme.text_primary else self.theme.text_muted,
                    .z_order = z,
                    .visual_hash = vhash,
                }).withText(opts.secondary_action_label));
            }
            if (has_act1) {
                const a1_hov = (self.hot_id == act1_wid);
                self.emitNativeWidget((graphics.NativeWidgetDesc{
                    .wid = act1_wid,
                    .kind = .button,
                    .variant = @backingInt(graphics.NativeButtonVariant.toolbar),
                    .font_role = .mono,
                    .font_size = 11.0,
                    .flags = .{ .borderless = true, .in_overlay = self.in_overlay },
                    .bounds = act1_rect,
                    .clip_rect = clip,
                    .corner_radius = 3.5,
                    .bg_color = if (a1_hov) self.theme.control_hover else Color.withAlpha(self.theme.control_bg, 160),
                    .fg_color = if (a1_hov) self.theme.text_primary else self.theme.text_muted,
                    .z_order = z,
                    .visual_hash = vhash,
                }).withText(opts.action_label));
            }
            if (emit_native_meta) {
                const meta_r = Rect.xywh(native_meta_x, r.top + (opts.height - 16.0) * 0.5, disp_meta_w + 4.0, 16.0);
                self.emitNativeWidget((graphics.NativeWidgetDesc{
                    .wid = resolved.wid ^ 0x3E7A_0001,
                    .kind = .label,
                    .font_role = .mono,
                    .font_size = 11.0,
                    .flags = .{ .in_overlay = self.in_overlay },
                    .bounds = meta_r,
                    .clip_rect = clip,
                    .fg_color = opts.meta_color orelse self.theme.text_muted,
                    .z_order = z,
                    .visual_hash = vhash,
                }).withText(display_meta));
            }
        }

        if (!native_surface and should_paint) {
            const hovered = (self.hot_id == resolved.wid or self.hot_id == act1_wid or self.hot_id == act2_wid);
            if (opts.selected or hovered) {
                self.paint.setStyle(.fill);
                self.paint.setColor(if (opts.selected) Color.rgb(55, 56, 57) else Color.rgb(42, 45, 46));
                self.canvas.drawRoundRect(r, 4.0, 4.0, self.paint);
                if (opts.selected) {
                    self.paint.setStyle(.stroke);
                    self.paint.setStrokeWidth(1.0);
                    self.paint.setColor(self.theme.accent);
                    self.canvas.drawRoundRect(Rect.ltrb(r.left + 0.5, r.top + 0.5, r.right - 0.5, r.bottom - 0.5), 4.0, 4.0, self.paint);
                }
            }

            tree_view_mod.drawTreeIndentGuides(self, r, opts.indent_level, 11.0, 14.0);

            const baseline_y = r.top + opts.height * 0.68;

            if (opts.icon_text.len > 0) {
                if (opts.icon_bg) |ibg| {
                    const badge_w = @max(14.0, icon_tw + 6.0);
                    const badge_r = Rect.xywh(r.left + indent_px + 6.0, r.top + (opts.height - 14.0) * 0.5, badge_w, 14.0);
                    self.paint.setStyle(.fill);
                    self.paint.setColor(ibg);
                    self.canvas.drawRoundRect(badge_r, 3.0, 3.0, self.paint);
                    self.paint.setColor(opts.icon_color orelse self.theme.accent_hover);
                    self.drawTextCached(self.font_mono, opts.icon_text, badge_r.left + (badge_w - icon_tw) * 0.5, baseline_y - 0.5);
                } else {
                    const slot_w = @max(13.0, icon_tw);
                    const icon_x = r.left + indent_px + 6.0 + (slot_w - icon_tw) * 0.5;
                    self.paint.setStyle(.fill);
                    self.paint.setColor(opts.icon_color orelse self.theme.accent_hover);
                    self.drawTextCached(self.font_mono, opts.icon_text, icon_x, baseline_y - 0.5);
                }
            }

            const show_actions = (hovered or (self.isTouchMode() and opts.selected)) and (has_act1 or has_act2);
            const actions_left_edge = if (has_act2) act2_rect.left else act1_rect.left;
            const meta_x = if (show_actions)
                actions_left_edge - disp_meta_w - 8.0
            else
                r.right - disp_meta_w - 8.0;
            const draw_meta = show_meta and (!show_actions or meta_x > text_x + 40.0);
            const text_max_right = if (show_actions)
                (if (draw_meta) meta_x - 6.0 else actions_left_edge - 6.0)
            else if (show_meta)
                r.right - meta_reserve - 6.0
            else
                r.right - 6.0;

            if (text_max_right > text_x) {
                const save_txt = self.canvas.save();
                defer self.canvas.restoreToCount(save_txt);
                self.canvas.clipRect(Rect.ltrb(text_x, r.top, text_max_right, r.bottom), .intersect, false);
                self.paint.setStyle(.fill);
                self.paint.setColor(opts.text_color orelse (if (opts.selected) self.theme.text_primary else Color.rgb(204, 206, 210)));
                const disp_lbl = elideTextToWidth(self, label_font, resolved.display, text_max_right - text_x);
                self.drawTextCached(label_font, disp_lbl, text_x, baseline_y);
            }

            if (show_actions) {
                if (has_act2) {
                    const a2_hov = (self.hot_id == act2_wid);
                    self.paint.setStyle(.fill);
                    self.paint.setColor(if (a2_hov) self.theme.control_hover else self.theme.control_bg);
                    self.canvas.drawRoundRect(act2_rect, 3.5, 3.5, self.paint);
                    self.paint.setColor(if (a2_hov) self.theme.text_primary else self.theme.text_muted);
                    self.drawTextCached(self.font_mono, opts.secondary_action_label, act2_rect.left + (act2_w - act2_tw) * 0.5, baseline_y - 0.5);
                }
                if (has_act1) {
                    const a1_hov = (self.hot_id == act1_wid);
                    self.paint.setStyle(.fill);
                    self.paint.setColor(if (a1_hov) self.theme.control_hover else self.theme.control_bg);
                    self.canvas.drawRoundRect(act1_rect, 3.5, 3.5, self.paint);
                    self.paint.setColor(if (a1_hov) self.theme.text_primary else self.theme.text_muted);
                    self.drawTextCached(self.font_mono, opts.action_label, act1_rect.left + (act1_w - act1_tw) * 0.5, baseline_y - 0.5);
                }
            }

            if (draw_meta) {
                self.paint.setColor(opts.meta_color orelse self.theme.text_muted);
                self.drawTextCached(self.font_mono, display_meta, meta_x, baseline_y - 0.5);
            }
        }

        if (res.clicked or res.action_clicked or res.secondary_action_clicked) {
            if (self.reconciler != null) {
                self.notifyStateChanged();
                self.markDirty(r);
            } else {
                self.invalidateWindow();
            }
        }
        return res;
    }

    /// Renders an expandable/collapsible directory node in a hierarchical file tree with vertical
    /// indent guides (`indent_level`), vector chevron, vector folder icon, and folder label.
    /// Toggles `expanded.*` when clicked and returns the current `expanded.*` state.
    pub fn treeFolderNode(
        self: *Context,
        raw_label: []const u8,
        indent_level: usize,
        expanded: *bool,
        meta: []const u8,
    ) bool {
        return self.treeFolderNodeEx(raw_label, indent_level, expanded, meta).expanded;
    }

    /// Extended variant of `treeFolderNode` that returns `TreeFolderResult` including `.right_clicked`.
    pub fn treeFolderNodeEx(
        self: *Context,
        raw_label: []const u8,
        indent_level: usize,
        expanded: *bool,
        meta: []const u8,
    ) TreeFolderResult {
        const resolved = self.resolveIdAndLabel(raw_label);
        const h: f32 = if (self.isTouchMode()) 30.0 else 22.0;
        const r = self.nextRect(0, h);
        const native_surface = self.useNativeForSurface(r);
        const clicked = self.pollClickControl(resolved.wid, r, native_surface);
        var right_clicked = false;
        const hovered = (self.hot_id == resolved.wid);
        const vhash = reconciler_mod.hashValueFields(.{
            expanded.*,
            hovered,
            indent_level,
            meta,
            resolved.display,
            self.isTouchMode(),
            self.theme.text_primary,
            self.theme.text_muted,
        });

        if (self.pass == .input) {
            if (clicked) {
                expanded.* = !expanded.*;
                if (self.reconciler != null) {
                    self.notifyStateChanged();
                    self.markDirty(r);
                } else {
                    self.requestNextFrame();
                }
            } else if (self.right_mouse_pressed and self.isHovered(r)) {
                right_clicked = true;
                self.markDirty(r);
                if (self.reconciler != null) self.notifyStateChanged();
            }

            if (self.reconciler != null) {
                self.recordReconcilerWidget(resolved.wid, r, vhash);
            }

            if (native_surface) {
                const indent_px: f32 = @as(f32, @floatFromInt(indent_level)) * 14.0;
                const fg = if (hovered or expanded.*) self.theme.text_primary else self.theme.text_muted;
                const row_r = Rect.ltrb(r.left + indent_px, r.top, r.right, r.bottom);
                self.emitNativeWidget((graphics.NativeWidgetDesc{
                    .wid = resolved.wid,
                    .kind = .button,
                    .variant = @backingInt(graphics.NativeButtonVariant.tab),
                    .font_role = .body,
                    .font_size = 12.5,
                    .flags = .{ .in_overlay = self.in_overlay },
                    .icon_id = @backingInt(if (expanded.*) Icon.chevron_down else Icon.chevron_right) + 1,
                    .bounds = row_r,
                    .clip_rect = self.activeClipRect(),
                    .corner_radius = 4.0,
                    .bg_color = if (hovered) self.theme.control_bg else Color.transparent,
                    .fg_color = fg,
                    .border_color = if (std.mem.eql(u8, meta, "•")) Color.rgb(215, 165, 90) else self.theme.text_muted,
                    .float_val = 4.0,
                    .z_order = if (self.in_overlay) 1 else 0,
                    .visual_hash = vhash,
                }).withText(resolved.display).withAuxText(meta));
            }
        }

        if (!native_surface and self.shouldPaint(r)) {
            if (hovered) {
                self.paint.setStyle(.fill);
                self.paint.setColor(Color.rgb(42, 45, 46));
                self.canvas.drawRoundRect(r, 4.0, 4.0, self.paint);
            }

            const indent_px: f32 = @as(f32, @floatFromInt(indent_level)) * 14.0;
            tree_view_mod.drawTreeIndentGuides(self, r, indent_level, 11.0, 14.0);

            const chev_r = Rect.xywh(r.left + indent_px + 4.0, r.top + (h - 16.0) * 0.5, 14.0, 16.0);
            self.drawIcon(
                if (expanded.*) .chevron_down else .chevron_right,
                chev_r,
                if (hovered) self.theme.text_primary else self.theme.text_muted,
            );

            const baseline_y = r.top + h * 0.68;
            const text_x = r.left + indent_px + 20.0;
            const is_dot_meta = std.mem.eql(u8, meta, "•");
            const mw = if (meta.len > 0 and !is_dot_meta) self.measureTextCached(self.font_mono, meta) else if (is_dot_meta) @as(f32, 8.0) else 0.0;
            const show_meta = (meta.len > 0 and r.left + indent_px + 60.0 + mw < r.right - 6.0);
            const text_max_right = if (show_meta) r.right - mw - 12.0 else r.right - 6.0;

            if (text_max_right > text_x) {
                const save_txt = self.canvas.save();
                defer self.canvas.restoreToCount(save_txt);
                self.canvas.clipRect(Rect.ltrb(text_x, r.top, text_max_right, r.bottom), .intersect, false);
                self.paint.setStyle(.fill);
                self.paint.setColor(if (hovered or expanded.*) self.theme.text_primary else Color.rgb(204, 206, 210));
                self.drawTextCached(self.font_body, resolved.display, text_x, baseline_y);
            }

            if (show_meta) {
                self.paint.setStyle(.fill);
                if (is_dot_meta) {
                    self.paint.setColor(Color.rgb(215, 165, 90));
                    self.canvas.drawCircle(r.right - 10.0, (r.top + r.bottom) * 0.5, 2.2, self.paint);
                } else {
                    self.paint.setColor(self.theme.text_muted);
                    self.drawTextCached(self.font_mono, meta, r.right - mw - 8.0, baseline_y - 0.5);
                }
            }
        }

        return .{ .expanded = expanded.*, .clicked = clicked, .right_clicked = right_clicked };
    }

    /// Renders a breadcrumb bar with `>` segment separators and a bottom border line.
    pub fn breadcrumbs(self: *Context, crumb_text: []const u8) void {
        const r = self.nextRect(0, 24.0);
        if (self.pass == .input and self.reconciler != null) {
            self.recordReconcilerWidget(
                self.structuralAutoWid(0xB8EA_DC80),
                r,
                hashValueFields(.{crumb_text}),
            );
        }
        if (!self.shouldPaint(r)) return;

        const save_count = self.canvas.save();
        defer self.canvas.restoreToCount(save_count);
        self.canvas.clipRect(r, .intersect, false);

        self.paint.setStyle(.fill);
        self.paint.setColor(self.theme.bg_canvas);
        self.canvas.drawRect(r, self.paint);

        self.paint.setColor(self.theme.text_muted);
        self.drawTextCached(self.font_mono, crumb_text, r.left + 14.0, r.top + 16.0);

        self.paint.setColor(self.theme.border_subtle);
        self.canvas.drawRect(Rect.xywh(r.left, r.bottom - 1.0, r.right - r.left, 1.0), self.paint);
    }

    /// Renders an interactive single-line text input field with placeholder text, focus border,
    /// backspace/clear handling (`Backspace`, `Cmd+Backspace`), and `Enter`/`Escape` signals.
    pub fn textField(
        self: *Context,
        raw_label: []const u8,
        buf: []u8,
        len: *usize,
        placeholder: []const u8,
        w_spec: Size,
    ) TextFieldResult {
        return self.textFieldEx(raw_label, buf, len, placeholder, .{ .w = w_spec });
    }

    /// Convenience wrapper around `textFieldEx` for a `platform.InlineString(capacity)` pointer.
    pub fn textFieldInline(
        self: *Context,
        raw_label: []const u8,
        inline_str: anytype,
        placeholder: []const u8,
        opts: TextFieldOptions,
    ) TextFieldResult {
        return self.textFieldEx(raw_label, &inline_str.buf, &inline_str.len, placeholder, opts);
    }

    /// Search-styled inline text input (`NSSearchField` in native macOS mode; rounded search box in Skia).
    pub fn searchFieldInline(
        self: *Context,
        raw_label: []const u8,
        inline_str: anytype,
        placeholder: []const u8,
        opts: TextFieldOptions,
    ) TextFieldResult {
        var search_opts = opts;
        search_opts.is_search = true;
        search_opts.use_body_font = true;
        return self.textFieldInline(raw_label, inline_str, placeholder, search_opts);
    }

    const WrappedLine = text_input_mod.WrappedLine;
    const findVisualLineForOffset = text_input_mod.findVisualLineForOffset;

    pub fn getTextInputState(self: *Context, raw_label: []const u8) *TextInputState {
        if (self.platform_ctx != null) {
            return self.useState(TextInputState, raw_label, .{});
        }
        return &self.fallback_text_input_state;
    }

    fn computeWrappedLines(
        self: *Context,
        slice: []const u8,
        font: Font,
        max_line_w: f32,
        out: []WrappedLine,
    ) usize {
        if (out.len == 0) return 0;
        var count: usize = 0;
        var pos: usize = 0;
        while (pos <= slice.len and count < out.len) {
            const nl_pos = std.mem.indexOfScalarPos(u8, slice, pos, '\n');
            const hard_end = nl_pos orelse slice.len;
            const hard_line = slice[pos..hard_end];

            if (hard_line.len == 0) {
                out[count] = .{
                    .start = pos,
                    .end = pos,
                    .hard_start = pos,
                    .hard_end = hard_end,
                    .is_hard_end = true,
                };
                count += 1;
            } else {
                var sub_start = pos;
                while (sub_start < hard_end and count < out.len) {
                    const rem = slice[sub_start..hard_end];
                    if (self.measureTextCached(font, rem) <= max_line_w or count + 1 == out.len) {
                        out[count] = .{
                            .start = sub_start,
                            .end = hard_end,
                            .hard_start = pos,
                            .hard_end = hard_end,
                            .is_hard_end = true,
                        };
                        count += 1;
                        break;
                    }

                    // Step word-by-word (measuring at space boundaries first)
                    var last_space: usize = 0;
                    var scan: usize = 0;
                    while (scan < rem.len) {
                        // Advance through non-space word characters
                        while (scan < rem.len and rem[scan] != ' ') : (scan += 1) {}
                        // Include trailing spaces after the word
                        var after_spaces = scan;
                        while (after_spaces < rem.len and rem[after_spaces] == ' ') : (after_spaces += 1) {}

                        const check_end = if (after_spaces > scan) after_spaces else scan;
                        if (check_end == 0) break;
                        if (self.measureTextCached(font, rem[0..check_end]) <= max_line_w) {
                            last_space = check_end;
                            scan = check_end;
                        } else if (after_spaces > scan and self.measureTextCached(font, rem[0..scan]) <= max_line_w) {
                            // The word itself fits, and the trailing space crosses `max_line_w`
                            last_space = after_spaces;
                            break;
                        } else {
                            break;
                        }
                    }

                    var wrap_at: usize = last_space;
                    if (wrap_at == 0) {
                        // Single unbroken word exceeds `max_line_w`: step by UTF-8 codepoint
                        var split_idx: usize = 0;
                        while (split_idx < rem.len) {
                            var next_idx = split_idx + 1;
                            while (next_idx < rem.len and (rem[next_idx] & 0b1100_0000) == 0b1000_0000) : (next_idx += 1) {}
                            if (split_idx > 0 and self.measureTextCached(font, rem[0..next_idx]) > max_line_w) break;
                            split_idx = next_idx;
                        }
                        wrap_at = @max(@as(usize, 1), split_idx);
                    }

                    out[count] = .{
                        .start = sub_start,
                        .end = sub_start + wrap_at,
                        .hard_start = pos,
                        .hard_end = hard_end,
                        .is_hard_end = false,
                    };
                    count += 1;
                    sub_start += wrap_at;
                }
            }

            if (nl_pos) |nl| {
                pos = nl + 1;
            } else {
                break;
            }
        }
        if (count == 0) {
            out[0] = .{ .start = 0, .end = 0, .hard_start = 0, .hard_end = 0, .is_hard_end = true };
            return 1;
        }
        return count;
    }

    /// Measures the vertically auto-expanded pixel height for `textAreaEx` / `textAreaInlineEx`
    /// given `text`, target `width`, and `opts` (`min_lines` .. `max_lines`, `line_h`, `pad_x`, `pad_y`).
    pub fn measureTextAreaHeight(
        self: *Context,
        text: []const u8,
        width: f32,
        opts: TextAreaOptions,
    ) f32 {
        if (opts.max_lines == 0) return @max(24.0, opts.h);
        const text_font = if (opts.use_body_font) self.font_body else self.font_mono;
        const pad_x: f32 = opts.pad_x orelse (if (opts.borderless) 4.0 else 9.0);
        const max_line_w = @max(24.0, width - pad_x * 2.0);
        const min_l = @max(@as(usize, 1), opts.min_lines);
        const max_l = @max(min_l, opts.max_lines);
        if (text.len == 0) {
            return @as(f32, @floatFromInt(min_l)) * opts.line_h + opts.pad_y * 2.0;
        }
        var vlines: [256]WrappedLine = undefined;
        const vline_count = self.computeWrappedLines(text, text_font, max_line_w, &vlines);
        const vis_lines = std.math.clamp(vline_count, min_l, max_l);
        return @as(f32, @floatFromInt(vis_lines)) * opts.line_h + opts.pad_y * 2.0;
    }

    fn handleCommonTextKey(
        self: *Context,
        st: *TextInputState,
        buf: []u8,
        len: *usize,
        kev: platform.KeyEvent,
        allow_newlines: bool,
        allow_image_paste: bool,
    ) struct { handled: bool, changed: bool, visual_dirty: bool, pasted_image: ?platform.ClipboardImage = null } {
        const primary_mod = kev.cmd or kev.ctrl;
        const s = buf[0..@min(len.*, buf.len)];
        const cur: usize = @min(@as(usize, st.cursor), s.len);

        switch (kev.key) {
            .key_a => {
                if (primary_mod) {
                    st.selectAll(s.len);
                    return .{ .handled = true, .changed = false, .visual_dirty = true };
                }
            },
            .key_c => {
                if (primary_mod) {
                    if (st.hasSelection()) {
                        if (self.platform_ctx) |pctx| {
                            _ = pctx.setClipboardText(s[st.selStart()..st.selEnd()]);
                        }
                    }
                    return .{ .handled = true, .changed = false, .visual_dirty = false };
                }
            },
            .key_x => {
                if (primary_mod) {
                    if (st.hasSelection()) {
                        if (self.platform_ctx) |pctx| {
                            _ = pctx.setClipboardText(s[st.selStart()..st.selEnd()]);
                        }
                        st.saveUndo(buf, len.*);
                        const ch = st.deleteSelection(buf, len);
                        return .{ .handled = true, .changed = ch, .visual_dirty = ch };
                    }
                    return .{ .handled = true, .changed = false, .visual_dirty = false };
                }
            },
            .key_v => {
                if (primary_mod) {
                    if (self.platform_ctx) |pctx| {
                        if (allow_image_paste) {
                            if (pctx.getClipboardImageAlloc(self.arena)) |clip_img| {
                                return .{ .handled = true, .changed = false, .visual_dirty = true, .pasted_image = clip_img };
                            }
                        }
                        if (pctx.getClipboardTextAlloc(self.arena)) |clip| {
                            st.saveUndo(buf, len.*);
                            const ch = st.insertBytes(buf, len, clip, allow_newlines);
                            return .{ .handled = true, .changed = ch, .visual_dirty = ch };
                        }
                    }
                    return .{ .handled = true, .changed = false, .visual_dirty = false };
                }
            },
            .key_z => {
                if (primary_mod) {
                    const ch = st.performUndoSwap(buf, len);
                    return .{ .handled = true, .changed = ch, .visual_dirty = ch };
                }
            },
            .key_e => {
                if (kev.ctrl and !kev.cmd and !kev.alt and !kev.shift) {
                    const line_end = std.mem.indexOfScalarPos(u8, s, cur, '\n') orelse s.len;
                    st.cursor = @intCast(line_end);
                    st.anchor = st.cursor;
                    return .{ .handled = true, .changed = false, .visual_dirty = true };
                }
            },
            .key_u => {
                if (kev.ctrl and !kev.cmd and !kev.alt and !kev.shift) {
                    const line_start = if (std.mem.lastIndexOfScalar(u8, s[0..cur], '\n')) |nl| nl + 1 else 0;
                    if (cur > line_start) {
                        st.saveUndo(buf, len.*);
                        const ch = st.deleteRange(buf, len, line_start, cur);
                        return .{ .handled = true, .changed = ch, .visual_dirty = ch };
                    }
                    return .{ .handled = true, .changed = false, .visual_dirty = false };
                }
            },
            .key_k => {
                if (kev.ctrl and !kev.cmd and !kev.alt and !kev.shift) {
                    const line_end = std.mem.indexOfScalarPos(u8, s, cur, '\n') orelse s.len;
                    if (line_end > cur) {
                        st.saveUndo(buf, len.*);
                        const ch = st.deleteRange(buf, len, cur, line_end);
                        return .{ .handled = true, .changed = ch, .visual_dirty = ch };
                    }
                    return .{ .handled = true, .changed = false, .visual_dirty = false };
                }
            },
            .key_w => {
                if (kev.ctrl and !kev.cmd and !kev.alt and !kev.shift) {
                    if (cur > 0) {
                        st.saveUndo(buf, len.*);
                        const target = code_editor_mod.prevWordBoundary(s, cur);
                        const ch = st.deleteRange(buf, len, target, cur);
                        return .{ .handled = true, .changed = ch, .visual_dirty = ch };
                    }
                    return .{ .handled = true, .changed = false, .visual_dirty = false };
                }
            },
            .left => {
                if (!kev.shift and st.hasSelection() and !kev.cmd and !kev.alt) {
                    const target: u32 = @intCast(st.selStart());
                    st.cursor = target;
                    st.anchor = target;
                } else {
                    const target: usize = if (kev.cmd)
                        (if (std.mem.lastIndexOfScalar(u8, s[0..cur], '\n')) |nl| nl + 1 else 0)
                    else if (kev.alt)
                        code_editor_mod.prevWordBoundary(s, cur)
                    else
                        code_editor_mod.prevGraphemeBoundary(s, cur);
                    st.cursor = @intCast(target);
                    if (!kev.shift) st.anchor = st.cursor;
                }
                return .{ .handled = true, .changed = false, .visual_dirty = true };
            },
            .right => {
                if (!kev.shift and st.hasSelection() and !kev.cmd and !kev.alt) {
                    const target: u32 = @intCast(st.selEnd());
                    st.cursor = target;
                    st.anchor = target;
                } else {
                    const target: usize = if (kev.cmd)
                        (std.mem.indexOfScalarPos(u8, s, cur, '\n') orelse s.len)
                    else if (kev.alt)
                        code_editor_mod.nextWordBoundary(s, cur)
                    else
                        code_editor_mod.nextGraphemeBoundary(s, cur);
                    st.cursor = @intCast(target);
                    if (!kev.shift) st.anchor = st.cursor;
                }
                return .{ .handled = true, .changed = false, .visual_dirty = true };
            },
            .home => {
                const target: usize = if (std.mem.lastIndexOfScalar(u8, s[0..cur], '\n')) |nl| nl + 1 else 0;
                st.cursor = @intCast(target);
                if (!kev.shift) st.anchor = st.cursor;
                return .{ .handled = true, .changed = false, .visual_dirty = true };
            },
            .end => {
                const target: usize = std.mem.indexOfScalarPos(u8, s, cur, '\n') orelse s.len;
                st.cursor = @intCast(target);
                if (!kev.shift) st.anchor = st.cursor;
                return .{ .handled = true, .changed = false, .visual_dirty = true };
            },
            .backspace => {
                st.saveUndo(buf, len.*);
                if (st.hasSelection()) {
                    const ch = st.deleteSelection(buf, len);
                    return .{ .handled = true, .changed = ch, .visual_dirty = ch };
                } else if (cur > 0) {
                    const target: usize = if (kev.cmd) blk: {
                        const line_start = if (std.mem.lastIndexOfScalar(u8, s[0..cur], '\n')) |nl| nl + 1 else 0;
                        break :blk if (line_start < cur) line_start else (line_start - 1);
                    } else if (kev.alt)
                        code_editor_mod.prevWordBoundary(s, cur)
                    else
                        code_editor_mod.prevGraphemeBoundary(s, cur);
                    const ch = st.deleteRange(buf, len, target, cur);
                    return .{ .handled = true, .changed = ch, .visual_dirty = ch };
                }
                return .{ .handled = true, .changed = false, .visual_dirty = false };
            },
            .delete_forward => {
                st.saveUndo(buf, len.*);
                if (st.hasSelection()) {
                    const ch = st.deleteSelection(buf, len);
                    return .{ .handled = true, .changed = ch, .visual_dirty = ch };
                } else if (cur < s.len) {
                    const target: usize = if (kev.cmd)
                        (std.mem.indexOfScalarPos(u8, s, cur, '\n') orelse s.len)
                    else if (kev.alt)
                        code_editor_mod.nextWordBoundary(s, cur)
                    else
                        code_editor_mod.nextGraphemeBoundary(s, cur);
                    const ch = st.deleteRange(buf, len, cur, target);
                    return .{ .handled = true, .changed = ch, .visual_dirty = ch };
                }
                return .{ .handled = true, .changed = false, .visual_dirty = false };
            },
            else => return .{ .handled = false, .changed = false, .visual_dirty = false },
        }
        return .{ .handled = false, .changed = false, .visual_dirty = false };
    }

    /// Renders an interactive single-line text input field with customizable `TextFieldOptions`
    /// (including borderless composer mode and body vs. mono font selection).
    pub fn textFieldEx(
        self: *Context,
        raw_label: []const u8,
        buf: []u8,
        len: *usize,
        placeholder: []const u8,
        opts: TextFieldOptions,
    ) TextFieldResult {
        const resolved = self.resolveIdAndLabel(raw_label);
        const w = self.resolveWidth(opts.w);
        const r = self.nextRect(w, opts.h);
        const native_mode = self.useNativeForControl(r);
        var res = TextFieldResult{
            .focused = (self.focused_id == resolved.wid),
        };

        const st = self.getTextInputState(raw_label);
        const pad_x: f32 = opts.pad_x orelse (if (opts.borderless) 2.0 else self.ux.field_pad_x);
        const text_role: graphics.FontRole = if (opts.use_body_font) .body else .mono;
        const text_font = if (opts.use_body_font) self.font_body else self.font_mono;
        const clamped_len = @min(len.*, buf.len);
        const prefix_w: f32 = if (opts.prefix.len > 0) self.measureTextRole(text_role, opts.prefix) + 6.0 else 0.0;
        const search_icon_w: f32 = if (opts.is_search) 18.0 else 0.0;
        const content_left = r.left + pad_x + prefix_w + search_icon_w;

        if (self.pass == .input) {
            st.syncExternalContent(buf[0..clamped_len]);
            if (native_mode) {
                if (self.platform_ctx) |pctx| {
                    var got_focus_gained = false;
                    while (pctx.consumeNativeEvent(resolved.wid, .focus_gained) != null) {
                        got_focus_gained = true;
                    }
                    var got_focus_lost = false;
                    while (pctx.consumeNativeEvent(resolved.wid, .focus_lost) != null) {
                        got_focus_lost = true;
                    }
                    var got_text_changed = false;
                    while (pctx.consumeNativeEvent(resolved.wid, .text_changed) != null) {
                        got_text_changed = true;
                    }
                    var got_submitted = false;
                    while (pctx.consumeNativeEvent(resolved.wid, .text_submitted) != null) {
                        got_submitted = true;
                    }
                    var got_escaped = false;
                    while (pctx.consumeNativeEvent(resolved.wid, .text_escaped) != null) {
                        got_escaped = true;
                    }
                    var got_arrow_up = false;
                    while (pctx.consumeNativeEvent(resolved.wid, .arrow_up) != null) {
                        got_arrow_up = true;
                    }
                    var got_arrow_down = false;
                    while (pctx.consumeNativeEvent(resolved.wid, .arrow_down) != null) {
                        got_arrow_down = true;
                    }

                    if (got_focus_gained) {
                        self.focused_id = resolved.wid;
                        res.focused = true;
                        self.markDirty(r);
                        if (self.reconciler != null) self.notifyStateChanged();
                    }
                    if (got_focus_lost and !got_focus_gained and !got_text_changed) {
                        if (self.focused_id == resolved.wid) self.focused_id = 0;
                        res.focused = false;
                        self.markDirty(r);
                        if (self.reconciler != null) self.notifyStateChanged();
                    }
                    if (got_text_changed) {
                        var tmp_read: [4096]u8 = undefined;
                        if (pctx.readNativeWidgetText(resolved.wid, &tmp_read)) |new_slice| {
                            const copy_len = @min(new_slice.len, buf.len);
                            if (copy_len > 0) @memcpy(buf[0..copy_len], new_slice[0..copy_len]);
                            len.* = copy_len;
                            st.syncExternalContent(buf[0..copy_len]);
                            self.focused_id = resolved.wid;
                            res.focused = true;
                            res.changed = true;
                            self.markDirty(r);
                            if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
                        }
                    }
                    if (got_submitted) {
                        var tmp_read: [4096]u8 = undefined;
                        if (pctx.readNativeWidgetText(resolved.wid, &tmp_read)) |new_slice| {
                            const copy_len = @min(new_slice.len, buf.len);
                            if (copy_len != len.* or !std.mem.eql(u8, buf[0..@min(len.*, buf.len)], new_slice[0..copy_len])) {
                                if (copy_len > 0) @memcpy(buf[0..copy_len], new_slice[0..copy_len]);
                                len.* = copy_len;
                                st.syncExternalContent(buf[0..copy_len]);
                                res.changed = true;
                            }
                        }
                        res.submitted = true;
                        self.markDirty(r);
                        if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
                    }
                    if (got_escaped) {
                        res.escaped = true;
                        self.markDirty(r);
                        if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
                    }
                    if (got_arrow_up) {
                        res.arrow_up = true;
                        self.markDirty(r);
                        if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
                    }
                    if (got_arrow_down) {
                        res.arrow_down = true;
                        self.markDirty(r);
                        if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
                    }
                }
            }

            if (self.select_all_wid == resolved.wid) {
                self.select_all_wid = 0;
                st.selectAll(@min(len.*, buf.len));
                if (native_mode) {
                    self.native_select_all_wid = resolved.wid;
                }
                self.markDirty(r);
                if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
            }
            const native_captured = native_mode and (self.platform_ctx != null and self.platform_ctx.?.native_mouse_captured);
            const hovered = if (!native_captured) self.isHovered(r) else false;
            if (hovered) {
                self.hot_id = resolved.wid;
                if (!native_mode) self.setCursor(.ibeam);
            }
            if (!native_mode and st.ctx_menu_open) {
                const cm = self.handleTextInputContextMenu(resolved.wid, st, buf, len, false, false);
                if (cm.changed) res.changed = true;
                if (cm.visual_dirty or cm.changed) {
                    self.markDirty(r);
                    if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
                }
            }

            if (!native_mode) {
                if (self.mouse_pressed and hovered) {
                    self.focused_id = resolved.wid;
                    self.active_id = resolved.wid;
                    res.focused = true;
                    self.requestSoftKeyboard(true);

                    const slice = buf[0..@min(len.*, buf.len)];
                    const rel_x = @max(0.0, (self.mouse_x - content_left) + st.scroll_x);
                    const hit_off = code_editor_mod.findColumnAtX(self, text_font, slice, rel_x);

                    if (self.mouse_click_count >= 3) {
                        st.selectAll(slice.len);
                        st.drag_mode = 3;
                        st.drag_origin_start = 0;
                        st.drag_origin_end = @intCast(slice.len);
                    } else if (self.mouse_click_count == 2) {
                        const wr = code_editor_mod.wordRangeAtOffset(slice, hit_off);
                        st.anchor = @intCast(wr.start);
                        st.cursor = @intCast(wr.end);
                        st.drag_mode = 2;
                        st.drag_origin_start = @intCast(wr.start);
                        st.drag_origin_end = @intCast(wr.end);
                    } else if (self.isTouchMode() and !self.mouse_shift and st.hasSelection() and hit_off >= st.selStart() and hit_off <= st.selEnd()) {
                        st.drag_mode = 0;
                    } else {
                        st.cursor = @intCast(hit_off);
                        if (!self.mouse_shift) {
                            st.anchor = @intCast(hit_off);
                        }
                        st.drag_mode = 1;
                    }
                    self.markDirty(r);
                    if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
                } else if (!native_captured and self.mouse_down and self.active_id == resolved.wid and !self.mouse_pressed and st.drag_mode >= 1 and (!self.touch_panning or st.drag_mode >= 2)) {
                    const slice = buf[0..@min(len.*, buf.len)];
                    const rel_x = @max(0.0, (self.mouse_x - content_left) + st.scroll_x);
                    const drag_off = code_editor_mod.findColumnAtX(self, text_font, slice, rel_x);
                    const prev_cur = st.cursor;
                    const prev_anc = st.anchor;

                    if (st.drag_mode >= 3) {
                        st.selectAll(slice.len);
                    } else if (st.drag_mode == 2) {
                        const wr = code_editor_mod.wordRangeAtOffset(slice, drag_off);
                        if (wr.start < st.drag_origin_start) {
                            st.anchor = st.drag_origin_end;
                            st.cursor = @intCast(wr.start);
                        } else {
                            st.anchor = st.drag_origin_start;
                            st.cursor = @intCast(@max(@as(usize, st.drag_origin_end), wr.end));
                        }
                    } else {
                        st.cursor = @intCast(drag_off);
                    }
                    if (st.cursor != prev_cur or st.anchor != prev_anc) {
                        self.markDirty(r);
                        if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
                    }
                }
                if (self.mouse_released and self.active_id == resolved.wid) {
                    if (self.isTouchMode() and !self.touch_panning and !st.ctx_menu_open and st.drag_mode == 0 and hovered) {
                        const slice = buf[0..@min(len.*, buf.len)];
                        const rel_x = @max(0.0, (self.mouse_x - content_left) + st.scroll_x);
                        const tap_off = code_editor_mod.findColumnAtX(self, text_font, slice, rel_x);
                        st.cursor = @intCast(tap_off);
                        st.anchor = @intCast(tap_off);
                        self.markDirty(r);
                        if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
                    }
                    self.active_id = 0;
                    st.drag_mode = 0;
                }

                if (self.right_mouse_pressed and hovered) {
                    self.focused_id = resolved.wid;
                    res.focused = true;
                    res.right_clicked = true;
                    self.requestSoftKeyboard(true);
                    st.ctx_menu_open = true;
                    st.ctx_menu_opened_this_frame = false;
                    st.ctx_menu_x = self.mouse_x;
                    st.ctx_menu_y = self.mouse_y;
                    const slice = buf[0..@min(len.*, buf.len)];
                    const rel_x = @max(0.0, (self.mouse_x - content_left) + st.scroll_x);
                    const hit_off = code_editor_mod.findColumnAtX(self, text_font, slice, rel_x);
                    if (!st.hasSelection() or hit_off < st.selStart() or hit_off > st.selEnd()) {
                        st.cursor = @intCast(hit_off);
                        st.anchor = @intCast(hit_off);
                    }
                    self.markDirty(r);
                    if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
                }

                if (self.focused_id == resolved.wid) {
                    var visual_dirty = false;
                    for (self.key_events) |kev| {
                        const common = self.handleCommonTextKey(st, buf, len, kev, false, false);
                        if (common.handled) {
                            if (common.changed) res.changed = true;
                            if (common.visual_dirty) visual_dirty = true;
                            continue;
                        }
                        switch (kev.key) {
                            .enter => {
                                res.submitted = true;
                                visual_dirty = true;
                            },
                            .escape => {
                                res.escaped = true;
                                visual_dirty = true;
                            },
                            .up => {
                                if (kev.cmd) {
                                    st.cursor = 0;
                                    if (!kev.shift) st.anchor = 0;
                                }
                                res.arrow_up = true;
                                visual_dirty = true;
                            },
                            .down => {
                                if (kev.cmd) {
                                    st.cursor = @intCast(@min(len.*, buf.len));
                                    if (!kev.shift) st.anchor = st.cursor;
                                }
                                res.arrow_down = true;
                                visual_dirty = true;
                            },
                            .tab => {
                                res.tab_pressed = true;
                                visual_dirty = true;
                            },
                            else => {},
                        }
                    }

                    if (self.text_input.len > 0) {
                        st.saveUndo(buf, len.*);
                        if (st.insertBytes(buf, len, self.text_input, false)) {
                            res.changed = true;
                            visual_dirty = true;
                        }
                    }

                    // Keep caret visible horizontally inside the text field viewport
                    const slice = buf[0..@min(len.*, buf.len)];
                    const cur_clamped = @min(@as(usize, st.cursor), slice.len);
                    const caret_px = if (cur_clamped > 0) self.measureTextRole(text_role, slice[0..cur_clamped]) else 0.0;
                    const avail_w = @max(16.0, (r.right - content_left) - pad_x - 4.0);
                    if (caret_px - st.scroll_x > avail_w) {
                        st.scroll_x = caret_px - avail_w;
                    } else if (caret_px < st.scroll_x) {
                        st.scroll_x = @max(0.0, caret_px - 12.0);
                    }
                    const total_px = if (slice.len > 0) self.measureTextRole(text_role, slice) else 0.0;
                    if (total_px <= avail_w) {
                        st.scroll_x = 0.0;
                    }

                    if (res.changed or res.submitted or res.escaped or
                        res.arrow_up or res.arrow_down or res.tab_pressed or visual_dirty)
                    {
                        self.markDirty(r);
                        if (self.reconciler != null) self.notifyStateChanged();
                    }
                }
            }

            const final_slice = buf[0..@min(len.*, buf.len)];
            const select_all_native = (self.native_select_all_wid == resolved.wid);
            const vhash = if (native_mode)
                hashValueFields(.{
                    final_slice,
                    placeholder,
                    opts.prefix,
                    opts.borderless,
                    opts.use_body_font,
                    opts.is_search,
                    self.focused_id == resolved.wid,
                    select_all_native,
                    self.theme.control_bg,
                    self.theme.text_primary,
                    self.theme.border_subtle,
                })
            else
                hashValueFields(.{
                    final_slice,
                    placeholder,
                    opts.prefix,
                    st.cursor,
                    st.anchor,
                    st.scroll_x,
                    opts.borderless,
                    opts.use_body_font,
                    opts.is_search,
                    self.focused_id == resolved.wid,
                    self.hot_id == resolved.wid,
                });
            if (self.reconciler != null) {
                self.recordReconcilerWidget(resolved.wid, r, vhash);
            }
            if (native_mode) {
                self.emitNativeWidget((graphics.NativeWidgetDesc{
                    .wid = resolved.wid,
                    .kind = .text_field,
                    .font_role = text_role,
                    .font_size = self.font_sizes.sizeForRole(text_role),
                    .flags = .{
                        .borderless = opts.borderless,
                        .focused = (self.focused_id == resolved.wid),
                        .in_overlay = self.in_overlay,
                        .is_search = opts.is_search,
                        .select_all_on_focus = select_all_native,
                    },
                    .bounds = r,
                    .clip_rect = self.activeClipRect(),
                    .corner_radius = 6.0,
                    .bg_color = self.theme.control_bg,
                    .fg_color = self.theme.text_primary,
                    .border_color = self.theme.border_subtle,
                    .accent_color = self.theme.accent,
                    .z_order = if (self.in_overlay) 1 else 0,
                    .visual_hash = vhash,
                }).withText(final_slice).withAuxText(placeholder));
            }
        }

        if (self.pass == .paint) {
            const slice_paint = buf[0..@min(len.*, buf.len)];
            st.syncExternalContent(slice_paint);
            if (self.select_all_wid == resolved.wid) {
                st.selectAll(slice_paint.len);
                self.select_all_wid = 0;
            }
            const cur_clamped = @min(@as(usize, st.cursor), slice_paint.len);
            const caret_px = if (cur_clamped > 0) self.measureTextRole(text_role, slice_paint[0..cur_clamped]) else 0.0;
            const avail_w = @max(16.0, (r.right - content_left) - pad_x - 4.0);
            if (caret_px - st.scroll_x > avail_w) {
                st.scroll_x = caret_px - avail_w;
            } else if (caret_px < st.scroll_x) {
                st.scroll_x = @max(0.0, caret_px - 12.0);
            }
            const total_px = if (slice_paint.len > 0) self.measureTextRole(text_role, slice_paint) else 0.0;
            if (total_px <= avail_w) {
                st.scroll_x = 0.0;
            }
        }

        if (!native_mode and self.shouldPaint(r)) {
            const p = self.painter();
            const is_focused = (self.focused_id == resolved.wid);
            if (!opts.borderless) {
                const rad: f32 = if (opts.is_search) 8.0 else 6.0;
                const field_bg = if (opts.is_search) self.theme.control_bg else self.theme.bg_canvas;
                p.fillRect(r, field_bg, rad);
                p.strokeRect(r, if (is_focused) self.theme.accent else self.theme.border_subtle, if (is_focused) 1.4 else 1.0, rad);
            }

            const save_c = p.save();
            defer p.restoreToCount(save_c);
            p.clipRect(r);

            const slice = buf[0..@min(len.*, buf.len)];
            const baseline_y = r.top + opts.h * 0.68;
            const text_x = content_left - st.scroll_x;

            if (opts.is_search and self.has_canvas) {
                self.drawIcon(.search, Rect.xywh(r.left + pad_x - 1.0, r.top + (opts.h - 14.0) * 0.5, 14.0, 14.0), self.theme.text_muted);
            }

            if (opts.prefix.len > 0) {
                p.drawText(text_role, opts.prefix, r.left + pad_x, baseline_y, if (is_focused) self.theme.accent else self.theme.text_muted);
                p.clipRect(Rect.ltrb(content_left - 1.0, r.top, r.right, r.bottom));
            }

            if (is_focused and st.hasSelection() and slice.len > 0) {
                const s_start = @min(st.selStart(), slice.len);
                const s_end = @min(st.selEnd(), slice.len);
                if (s_end > s_start) {
                    const x0 = text_x + (if (s_start > 0) p.measureText(text_role, slice[0..s_start]) else 0.0);
                    const x1 = text_x + p.measureText(text_role, slice[0..s_end]);
                    const sel_y = r.top + (opts.h - 18.0) * 0.5;
                    p.fillRect(Rect.xywh(x0, @round(sel_y), @max(2.0, x1 - x0), 18.0), Color.argb(95, 56, 139, 253), 0);
                }
            }

            if (slice.len > 0) {
                p.drawText(text_role, slice, text_x, baseline_y, self.theme.text_primary);
            } else if (placeholder.len > 0) {
                p.drawText(.body, placeholder, content_left, baseline_y, self.theme.text_muted);
            }

            if (is_focused) {
                const cur_clamped = @min(@as(usize, st.cursor), slice.len);
                const text_w = if (cur_clamped > 0) p.measureText(text_role, slice[0..cur_clamped]) else 0.0;
                const min_caret_x = @min(content_left, @max(r.left + 2.0, r.right - 4.0));
                const max_caret_x = @max(min_caret_x, r.right - 4.0);
                const caret_x = std.math.clamp(text_x + 0.5 + text_w, min_caret_x, max_caret_x);
                const caret_y = r.top + (opts.h - 16.0) * 0.5;
                if (self.platform_ctx) |pctx| {
                    pctx.ime_cursor_x = caret_x;
                    pctx.ime_cursor_y = caret_y;
                    pctx.ime_cursor_h = 16.0;
                }
                p.fillRect(Rect.xywh(caret_x, caret_y, 2.0, 16.0), self.theme.accent_hover, 1.0);
            }
        }
        if (!native_mode and self.pass == .paint and st.ctx_menu_open) {
            _ = self.handleTextInputContextMenu(resolved.wid, st, buf, len, false, false);
        }

        return res;
    }

    /// Convenience wrapper around `textArea` for a `platform.InlineString(capacity)` pointer.
    pub fn textAreaInline(
        self: *Context,
        raw_label: []const u8,
        inline_str: anytype,
        placeholder: []const u8,
        w_spec: Size,
        height: f32,
    ) TextFieldResult {
        return self.textAreaEx(raw_label, &inline_str.buf, &inline_str.len, placeholder, .{
            .w = w_spec,
            .h = @max(44.0, height),
        });
    }

    /// Convenience wrapper around `textAreaEx` for a `platform.InlineString(capacity)` pointer
    /// with full `TextAreaOptions` (including `min_lines`..`max_lines` vertical auto-expansion,
    /// `borderless`, `use_body_font`, and `submit_on_enter`).
    pub fn textAreaInlineEx(
        self: *Context,
        raw_label: []const u8,
        inline_str: anytype,
        placeholder: []const u8,
        opts: TextAreaOptions,
    ) TextFieldResult {
        return self.textAreaEx(raw_label, &inline_str.buf, &inline_str.len, placeholder, opts);
    }

    /// Renders an interactive multi-line text area input field with soft word-wrapping,
    /// newline support (`Enter` inserts a newline, `Cmd+Enter` / `Ctrl+Enter` submits),
    /// clipboard paste (`Cmd+V`), and auto-scrolling to keep the active cursor line in view.
    pub fn textArea(
        self: *Context,
        raw_label: []const u8,
        buf: []u8,
        len: *usize,
        placeholder: []const u8,
        w_spec: Size,
        height: f32,
    ) TextFieldResult {
        return self.textAreaEx(raw_label, buf, len, placeholder, .{
            .w = w_spec,
            .h = @max(44.0, height),
        });
    }

    /// Extended multi-line text area with configurable `TextAreaOptions`:
    ///   - Word-wrapping (`computeWrappedLines`) using either `font_body` (`use_body_font = true`) or `font_mono`
    ///   - Optional vertical auto-expansion from `min_lines` to `max_lines` (`max_lines > 0`)
    ///   - Optional `borderless` mode for embedding inside composite cards
    ///   - Configurable `submit_on_enter` (`true`: `Enter` submits and `Shift+Enter`/`Alt+Enter` inserts newline;
    ///     `false`: `Enter` inserts newline and `Cmd+Enter`/`Ctrl+Enter` submits)
    pub fn textAreaEx(
        self: *Context,
        raw_label: []const u8,
        buf: []u8,
        len: *usize,
        placeholder: []const u8,
        opts: TextAreaOptions,
    ) TextFieldResult {
        const resolved = self.resolveIdAndLabel(raw_label);
        const w = self.resolveWidth(opts.w);
        const st = self.getTextInputState(raw_label);
        const text_role: graphics.FontRole = if (opts.use_body_font) .body else .mono;
        const text_font = if (opts.use_body_font) self.font_body else self.font_mono;
        const pad_x: f32 = opts.pad_x orelse (if (opts.borderless) 4.0 else 9.0);
        const pad_y: f32 = opts.pad_y;
        const line_h: f32 = opts.line_h;
        const pre_native = (comptime !enable_skia) or ((self.backend_mode == .native or self.backend_mode == .hybrid) and !self.force_painter_fallback);
        const painter_gutter_w: f32 = if (!pre_native and opts.show_line_numbers) 42.0 else 0.0;
        const max_line_w: f32 = if (opts.word_wrap) @max(24.0, w - painter_gutter_w - pad_x * 2.0) else 1.0e6;

        var res = TextFieldResult{
            .focused = (self.focused_id == resolved.wid),
        };
        var vlines: [256]WrappedLine = undefined;
        var visual_dirty = false;

        if (self.pass == .input) {
            st.syncExternalContent(buf[0..@min(len.*, buf.len)]);
            if (pre_native) {
                if (self.platform_ctx) |pctx| {
                    var got_focus_gained = false;
                    while (pctx.consumeNativeEvent(resolved.wid, .focus_gained) != null) {
                        got_focus_gained = true;
                    }
                    var got_focus_lost = false;
                    while (pctx.consumeNativeEvent(resolved.wid, .focus_lost) != null) {
                        got_focus_lost = true;
                    }
                    var got_text_changed = false;
                    while (pctx.consumeNativeEvent(resolved.wid, .text_changed) != null) {
                        got_text_changed = true;
                    }
                    var got_submitted = false;
                    while (pctx.consumeNativeEvent(resolved.wid, .text_submitted) != null) {
                        got_submitted = true;
                    }
                    var got_escaped = false;
                    while (pctx.consumeNativeEvent(resolved.wid, .text_escaped) != null) {
                        got_escaped = true;
                    }
                    var got_arrow_up = false;
                    while (pctx.consumeNativeEvent(resolved.wid, .arrow_up) != null) {
                        got_arrow_up = true;
                    }
                    var got_arrow_down = false;
                    while (pctx.consumeNativeEvent(resolved.wid, .arrow_down) != null) {
                        got_arrow_down = true;
                    }
                    var got_selection_changed = false;
                    while (pctx.consumeNativeEvent(resolved.wid, .selection_changed) != null) {
                        got_selection_changed = true;
                    }

                    if (got_focus_gained) {
                        self.focused_id = resolved.wid;
                        res.focused = true;
                        visual_dirty = true;
                        self.invalidateWindow();
                    }
                    if (got_focus_lost and !got_focus_gained and !got_text_changed) {
                        if (self.focused_id == resolved.wid) self.focused_id = 0;
                        res.focused = false;
                        visual_dirty = true;
                        self.invalidateWindow();
                    }
                    if (got_text_changed) {
                        const read_cap = @max(@as(usize, 1), buf.len);
                        if (self.arena.alloc(u8, read_cap)) |tmp_read| {
                            if (pctx.readNativeWidgetText(resolved.wid, tmp_read)) |new_slice| {
                                var copy_len = @min(new_slice.len, buf.len);
                                if (copy_len < new_slice.len) {
                                    while (copy_len > 0 and (new_slice[copy_len] & 0b1100_0000) == 0b1000_0000) : (copy_len -= 1) {}
                                }
                                if (copy_len > 0) @memcpy(buf[0..copy_len], new_slice[0..copy_len]);
                                len.* = copy_len;
                                st.syncExternalContent(buf[0..copy_len]);
                                self.focused_id = resolved.wid;
                                res.focused = true;
                                res.changed = true;
                                visual_dirty = true;
                                if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
                            }
                        } else |_| {}
                    }
                    if (got_submitted) {
                        const read_cap = @max(@as(usize, 1), buf.len);
                        if (self.arena.alloc(u8, read_cap)) |tmp_read| {
                            if (pctx.readNativeWidgetText(resolved.wid, tmp_read)) |new_slice| {
                                var copy_len = @min(new_slice.len, buf.len);
                                if (copy_len < new_slice.len) {
                                    while (copy_len > 0 and (new_slice[copy_len] & 0b1100_0000) == 0b1000_0000) : (copy_len -= 1) {}
                                }
                                if (copy_len != len.* or !std.mem.eql(u8, buf[0..@min(len.*, buf.len)], new_slice[0..copy_len])) {
                                    if (copy_len > 0) @memcpy(buf[0..copy_len], new_slice[0..copy_len]);
                                    len.* = copy_len;
                                    st.syncExternalContent(buf[0..copy_len]);
                                    res.changed = true;
                                }
                            }
                        } else |_| {}
                        res.submitted = true;
                        visual_dirty = true;
                        if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
                    }
                    if (got_escaped) {
                        res.escaped = true;
                        visual_dirty = true;
                        if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
                    }
                    if (got_selection_changed or got_text_changed or got_focus_gained) {
                        if (pctx.readNativeWidgetSelection(resolved.wid)) |sel| {
                            const cur_cap: u32 = @intCast(@min(len.*, buf.len));
                            const next_cur = @min(sel.cursor, cur_cap);
                            const next_anc = @min(sel.anchor, cur_cap);
                            if (st.cursor != next_cur or st.anchor != next_anc) {
                                st.cursor = next_cur;
                                st.anchor = next_anc;
                                visual_dirty = true;
                                if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
                            }
                        }
                    }
                    if (opts.read_only and self.focused_id == resolved.wid) {
                        const cur_slice = buf[0..@min(len.*, buf.len)];
                        for (self.key_events) |kev| {
                            if (kev.cmd and !kev.ctrl and kev.key == .key_c) {
                                if (pctx.readNativeWidgetSelection(resolved.wid)) |nsel| {
                                    st.cursor = @min(nsel.cursor, @as(u32, @intCast(cur_slice.len)));
                                    st.anchor = @min(nsel.anchor, @as(u32, @intCast(cur_slice.len)));
                                }
                                const lo = @min(@as(usize, st.selStart()), cur_slice.len);
                                const hi = @min(@as(usize, st.selEnd()), cur_slice.len);
                                if (hi > lo) {
                                    _ = pctx.setClipboardText(cur_slice[lo..hi]);
                                }
                            } else if (kev.cmd and !kev.ctrl and kev.key == .key_a) {
                                self.focusAndSelectAll(resolved.wid);
                            }
                        }
                    }
                }
            } else if (!opts.read_only and self.focused_id == resolved.wid) {
                for (self.key_events) |kev| {
                    const common = self.handleCommonTextKey(st, buf, len, kev, true, opts.allow_image_paste);
                    if (common.pasted_image) |img| res.pasted_image = img;
                    if (common.handled) {
                        if (common.changed) res.changed = true;
                        if (common.visual_dirty) visual_dirty = true;
                        continue;
                    }
                    switch (kev.key) {
                        .up => {
                            const slice = buf[0..@min(len.*, buf.len)];
                            if (kev.cmd) {
                                st.cursor = 0;
                                if (!kev.shift) st.anchor = 0;
                            } else {
                                const vline_count = self.computeWrappedLines(slice, text_font, max_line_w, &vlines);
                                const cur_vi = findVisualLineForOffset(vlines[0..vline_count], @min(@as(usize, st.cursor), slice.len));
                                if (cur_vi > 0) {
                                    const cur_vl = vlines[cur_vi];
                                    const col_x = self.measureTextRole(text_role, slice[cur_vl.start..@min(@as(usize, st.cursor), cur_vl.end)]);
                                    const prev_vl = vlines[cur_vi - 1];
                                    const new_col = code_editor_mod.findColumnAtX(self, text_font, slice[prev_vl.start..prev_vl.end], col_x);
                                    st.cursor = @intCast(prev_vl.start + new_col);
                                } else {
                                    st.cursor = 0;
                                    res.arrow_up = true;
                                }
                                if (!kev.shift) st.anchor = st.cursor;
                            }
                            visual_dirty = true;
                        },
                        .down => {
                            const slice = buf[0..@min(len.*, buf.len)];
                            if (kev.cmd) {
                                st.cursor = @intCast(slice.len);
                                if (!kev.shift) st.anchor = st.cursor;
                            } else {
                                const vline_count = self.computeWrappedLines(slice, text_font, max_line_w, &vlines);
                                const cur_vi = findVisualLineForOffset(vlines[0..vline_count], @min(@as(usize, st.cursor), slice.len));
                                if (cur_vi + 1 < vline_count) {
                                    const cur_vl = vlines[cur_vi];
                                    const col_x = self.measureTextRole(text_role, slice[cur_vl.start..@min(@as(usize, st.cursor), cur_vl.end)]);
                                    const next_vl = vlines[cur_vi + 1];
                                    const new_col = code_editor_mod.findColumnAtX(self, text_font, slice[next_vl.start..next_vl.end], col_x);
                                    st.cursor = @intCast(next_vl.start + new_col);
                                } else {
                                    st.cursor = @intCast(slice.len);
                                    res.arrow_down = true;
                                }
                                if (!kev.shift) st.anchor = st.cursor;
                            }
                            visual_dirty = true;
                        },
                        .enter => {
                            const should_submit = if (opts.submit_on_enter)
                                (!kev.shift and !kev.alt)
                            else
                                (kev.cmd or kev.ctrl);
                            if (should_submit) {
                                res.submitted = true;
                                visual_dirty = true;
                            } else {
                                st.saveUndo(buf, len.*);
                                if (st.insertBytes(buf, len, "\n", true)) {
                                    res.changed = true;
                                    visual_dirty = true;
                                }
                            }
                        },
                        .escape => {
                            res.escaped = true;
                            visual_dirty = true;
                        },
                        .tab => {
                            res.tab_pressed = true;
                            visual_dirty = true;
                        },
                        else => {},
                    }
                }

                if (self.text_input.len > 0) {
                    st.saveUndo(buf, len.*);
                    if (st.insertBytes(buf, len, self.text_input, true)) {
                        res.changed = true;
                        visual_dirty = true;
                    }
                }
            }
        }

        const box_h: f32 = if (self.pass == .input) blk: {
            const h_val = if (opts.max_lines > 0)
                self.measureTextAreaHeight(buf[0..@min(len.*, buf.len)], w, opts)
            else
                @max(24.0, opts.h);
            st.last_box_h = h_val;
            break :blk h_val;
        } else if (st.last_box_h > 0.0)
            st.last_box_h
        else if (opts.max_lines > 0)
            self.measureTextAreaHeight(buf[0..@min(len.*, buf.len)], w, opts)
        else
            @max(24.0, opts.h);

        const r = self.nextRect(w, box_h);
        const native_mode = self.useNativeForControl(r);
        const occluded_hybrid = if (comptime !enable_skia) false else ((self.backend_mode == .hybrid) and !self.force_painter_fallback and !self.in_overlay and self.isOccludedBySkiaOverlay(r));
        const first_baseline_y = r.top + pad_y + line_h * 0.76;
        const max_vis_lines = @max(1, @as(usize, @intFromFloat(@floor(((r.bottom - r.top) - @max(4.0, pad_y * 1.5)) / line_h))));
        const clamped_len = @min(len.*, buf.len);

        if (self.pass == .input) {
            if (self.select_all_wid == resolved.wid) {
                self.select_all_wid = 0;
                st.selectAll(clamped_len);
                if (native_mode) {
                    self.native_select_all_wid = resolved.wid;
                }
                self.markDirty(r);
                if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
            }
            const native_captured = native_mode and (self.platform_ctx != null and self.platform_ctx.?.native_mouse_captured);
            const hovered = if (!native_captured) self.isHovered(r) else false;
            if (hovered) {
                self.hot_id = resolved.wid;
                if (!native_mode) self.setCursor(.ibeam);
            }

            var scrolled_by_pointer = false;
            if (!native_mode) {
                if (hovered and @abs(self.scroll_dy) > 0.1) {
                    const slice = buf[0..@min(len.*, buf.len)];
                    const vline_count = self.computeWrappedLines(slice, text_font, max_line_w, &vlines);
                    if (vline_count > max_vis_lines) {
                        const max_scroll = vline_count - max_vis_lines;
                        if (self.isTouchMode()) {
                            st.scroll_accum_y += self.scroll_dy;
                            const whole_lines: isize = @intFromFloat(@trunc(st.scroll_accum_y / @max(1.0, line_h)));
                            if (whole_lines != 0) {
                                st.scroll_accum_y -= @as(f32, @floatFromInt(whole_lines)) * @max(1.0, line_h);
                                const cur_s: isize = @intCast(@min(@as(usize, st.scroll_line), max_scroll));
                                const next_s: usize = @intCast(std.math.clamp(cur_s - whole_lines, 0, @as(i32, @intCast(max_scroll))));
                                if (next_s != st.scroll_line) {
                                    st.scroll_line = @intCast(next_s);
                                    self.markDirty(r);
                                    if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
                                }
                                if (next_s == 0 or next_s == max_scroll) {
                                    st.scroll_accum_y = 0.0;
                                }
                            }
                        } else {
                            const step: i32 = if (self.scroll_dy < 0) 1 else -1;
                            const cur_s: i32 = @intCast(@min(@as(usize, st.scroll_line), max_scroll));
                            const next_s: usize = @intCast(std.math.clamp(cur_s + step, 0, @as(i32, @intCast(max_scroll))));
                            if (next_s != st.scroll_line) {
                                st.scroll_line = @intCast(next_s);
                                self.markDirty(r);
                                if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
                            }
                        }
                        scrolled_by_pointer = true;
                        self.scroll_dy = 0;
                    }
                }

                if (st.ctx_menu_open) {
                    const cm = self.handleTextInputContextMenu(resolved.wid, st, buf, len, true, opts.allow_image_paste);
                    if (cm.pasted_image) |img| res.pasted_image = img;
                    if (cm.changed) res.changed = true;
                    if (cm.visual_dirty or cm.changed) {
                        self.markDirty(r);
                        if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
                    }
                }

                if (self.mouse_pressed and hovered) {
                    self.focused_id = resolved.wid;
                    self.active_id = resolved.wid;
                    res.focused = true;
                    self.requestSoftKeyboard(true);

                    const slice = buf[0..@min(len.*, buf.len)];
                    const vline_count = self.computeWrappedLines(slice, text_font, max_line_w, &vlines);
                    const max_scroll = if (vline_count > max_vis_lines) vline_count - max_vis_lines else 0;
                    const start_line = @min(@as(usize, st.scroll_line), max_scroll);
                    const rel_y = @max(0.0, self.mouse_y - (r.top + pad_y));
                    const clicked_vis: usize = @intFromFloat(@floor(rel_y / line_h));
                    const target_vi = @min(start_line + clicked_vis, vline_count - 1);
                    const vl = vlines[target_vi];
                    const rel_x = @max(0.0, self.mouse_x - (r.left + pad_x));
                    const hit_off = vl.start + code_editor_mod.findColumnAtX(self, text_font, slice[vl.start..vl.end], rel_x);

                    if (self.mouse_click_count >= 3) {
                        const line_end_with_nl = if (vl.hard_end < slice.len and slice[vl.hard_end] == '\n') vl.hard_end + 1 else vl.hard_end;
                        st.anchor = @intCast(vl.hard_start);
                        st.cursor = @intCast(line_end_with_nl);
                        st.drag_mode = 3;
                        st.drag_origin_start = @intCast(vl.hard_start);
                        st.drag_origin_end = @intCast(line_end_with_nl);
                    } else if (self.mouse_click_count == 2) {
                        const wr = code_editor_mod.wordRangeAtOffset(slice, hit_off);
                        st.anchor = @intCast(wr.start);
                        st.cursor = @intCast(wr.end);
                        st.drag_mode = 2;
                        st.drag_origin_start = @intCast(wr.start);
                        st.drag_origin_end = @intCast(wr.end);
                    } else if (self.isTouchMode() and !self.mouse_shift and st.hasSelection() and hit_off >= st.selStart() and hit_off <= st.selEnd()) {
                        st.drag_mode = 0;
                    } else {
                        st.cursor = @intCast(hit_off);
                        if (!self.mouse_shift) {
                            st.anchor = @intCast(hit_off);
                        }
                        st.drag_mode = 1;
                    }
                    self.markDirty(r);
                    if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
                } else if (self.mouse_down and self.active_id == resolved.wid and !self.mouse_pressed and st.drag_mode >= 1 and (!self.isTouchMode() or !self.touch_panning or st.drag_mode >= 2)) {
                    const slice = buf[0..@min(len.*, buf.len)];
                    const vline_count = self.computeWrappedLines(slice, text_font, max_line_w, &vlines);
                    const max_scroll = if (vline_count > max_vis_lines) vline_count - max_vis_lines else 0;
                    const start_line = @min(@as(usize, st.scroll_line), max_scroll);
                    const rel_y = @max(0.0, self.mouse_y - (r.top + pad_y));
                    const clicked_vis: usize = @intFromFloat(@floor(rel_y / line_h));
                    const target_vi = @min(start_line + clicked_vis, vline_count - 1);
                    const vl = vlines[target_vi];
                    const rel_x = @max(0.0, self.mouse_x - (r.left + pad_x));
                    const drag_off = vl.start + code_editor_mod.findColumnAtX(self, text_font, slice[vl.start..vl.end], rel_x);
                    const prev_cur = st.cursor;
                    const prev_anc = st.anchor;

                    if (st.drag_mode >= 3) {
                        const line_end_with_nl = if (vl.hard_end < slice.len and slice[vl.hard_end] == '\n') vl.hard_end + 1 else vl.hard_end;
                        if (vl.hard_start < st.drag_origin_start) {
                            st.anchor = st.drag_origin_end;
                            st.cursor = @intCast(vl.hard_start);
                        } else {
                            st.anchor = st.drag_origin_start;
                            st.cursor = @intCast(@max(@as(usize, st.drag_origin_end), line_end_with_nl));
                        }
                    } else if (st.drag_mode == 2) {
                        const wr = code_editor_mod.wordRangeAtOffset(slice, drag_off);
                        if (wr.start < st.drag_origin_start) {
                            st.anchor = st.drag_origin_end;
                            st.cursor = @intCast(wr.start);
                        } else {
                            st.anchor = st.drag_origin_start;
                            st.cursor = @intCast(@max(@as(usize, st.drag_origin_end), wr.end));
                        }
                    } else {
                        st.cursor = @intCast(drag_off);
                    }
                    if (st.cursor != prev_cur or st.anchor != prev_anc) {
                        self.markDirty(r);
                        if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
                    }
                }
                if (self.mouse_released and self.active_id == resolved.wid) {
                    if (self.isTouchMode() and !self.touch_panning and !st.ctx_menu_open and st.drag_mode == 0 and hovered) {
                        const slice = buf[0..@min(len.*, buf.len)];
                        const vline_count = self.computeWrappedLines(slice, text_font, max_line_w, &vlines);
                        const max_scroll = if (vline_count > max_vis_lines) vline_count - max_vis_lines else 0;
                        const start_line = @min(@as(usize, st.scroll_line), max_scroll);
                        const rel_y = @max(0.0, self.mouse_y - (r.top + pad_y));
                        const clicked_vis: usize = @intFromFloat(@floor(rel_y / line_h));
                        const target_vi = @min(start_line + clicked_vis, vline_count - 1);
                        const vl = vlines[target_vi];
                        const rel_x = @max(0.0, self.mouse_x - (r.left + pad_x));
                        const tap_off = vl.start + code_editor_mod.findColumnAtX(self, text_font, slice[vl.start..vl.end], rel_x);
                        st.cursor = @intCast(tap_off);
                        st.anchor = @intCast(tap_off);
                        self.markDirty(r);
                        if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
                    }
                    self.active_id = 0;
                    st.drag_mode = 0;
                }

                if (self.right_mouse_pressed and hovered) {
                    self.focused_id = resolved.wid;
                    res.focused = true;
                    res.right_clicked = true;
                    self.requestSoftKeyboard(true);
                    st.ctx_menu_open = true;
                    st.ctx_menu_opened_this_frame = false;
                    st.ctx_menu_x = self.mouse_x;
                    st.ctx_menu_y = self.mouse_y;
                    const slice = buf[0..@min(len.*, buf.len)];
                    const vline_count = self.computeWrappedLines(slice, text_font, max_line_w, &vlines);
                    const max_scroll = if (vline_count > max_vis_lines) vline_count - max_vis_lines else 0;
                    const start_line = @min(@as(usize, st.scroll_line), max_scroll);
                    const rel_y = @max(0.0, self.mouse_y - (r.top + pad_y));
                    const clicked_vis: usize = @intFromFloat(@floor(rel_y / line_h));
                    const target_vi = @min(start_line + clicked_vis, vline_count - 1);
                    const vl = vlines[target_vi];
                    const rel_x = @max(0.0, self.mouse_x - (r.left + pad_x));
                    const hit_off = vl.start + code_editor_mod.findColumnAtX(self, text_font, slice[vl.start..vl.end], rel_x);
                    if (!st.hasSelection() or hit_off < st.selStart() or hit_off > st.selEnd()) {
                        st.cursor = @intCast(hit_off);
                        st.anchor = @intCast(hit_off);
                    }
                    self.markDirty(r);
                    if (self.reconciler != null) self.notifyStateChanged() else self.invalidateWindow();
                }

                if (self.focused_id == resolved.wid and !scrolled_by_pointer) {
                    // Keep active caret visual line scrolled into view
                    const slice = buf[0..@min(len.*, buf.len)];
                    const vline_count = self.computeWrappedLines(slice, text_font, max_line_w, &vlines);
                    const cur_vi = findVisualLineForOffset(vlines[0..vline_count], @min(@as(usize, st.cursor), slice.len));
                    const max_scroll = if (vline_count > max_vis_lines) vline_count - max_vis_lines else 0;
                    var scroll_line: usize = @min(@as(usize, st.scroll_line), max_scroll);
                    if (cur_vi < scroll_line) {
                        scroll_line = cur_vi;
                    } else if (cur_vi >= scroll_line + max_vis_lines) {
                        scroll_line = (cur_vi + 1) - max_vis_lines;
                    }
                    st.scroll_line = @intCast(scroll_line);

                    if (res.changed or res.submitted or res.escaped or
                        res.arrow_up or res.arrow_down or res.tab_pressed or visual_dirty)
                    {
                        self.markDirty(r);
                        if (self.reconciler != null) self.notifyStateChanged();
                    }
                }
            } else if (res.changed or res.submitted or res.escaped or visual_dirty) {
                self.markDirty(r);
                if (self.reconciler != null) self.notifyStateChanged();
            }

            const final_slice = buf[0..@min(len.*, buf.len)];
            const cap_u32: u32 = @intCast(final_slice.len);
            const req_sel: ?graphics.NativeWidgetSelection = opts.pending_selection orelse
                self.consumePendingSelection(resolved.wid);
            if (req_sel) |pending_sel| {
                st.anchor = @min(pending_sel.anchor, cap_u32);
                st.cursor = @min(pending_sel.cursor, cap_u32);
                self.setNativeSelection(resolved.wid, st.anchor, st.cursor);
                if (!native_mode) {
                    const vline_count = self.computeWrappedLines(final_slice, text_font, max_line_w, &vlines);
                    const cur_vi = findVisualLineForOffset(vlines[0..vline_count], @min(@as(usize, st.cursor), final_slice.len));
                    const max_scroll = if (vline_count > max_vis_lines) vline_count - max_vis_lines else 0;
                    var scroll_line: usize = @min(@as(usize, st.scroll_line), max_scroll);
                    if (cur_vi < scroll_line) {
                        scroll_line = cur_vi;
                    } else if (cur_vi >= scroll_line + max_vis_lines) {
                        scroll_line = (cur_vi + 1) - max_vis_lines;
                    }
                    st.scroll_line = @intCast(scroll_line);
                }
                self.markDirty(r);
            }
            const native_sel_opt = self.getNativeSelection(resolved.wid);
            const apply_selection_native = (native_sel_opt != null);
            const latched_anchor = if (native_sel_opt) |ns| @min(ns.anchor, cap_u32) else 0;
            const latched_cursor = if (native_sel_opt) |ns| @min(ns.cursor, cap_u32) else 0;
            const eff_ph = if (placeholder.len > 0) placeholder else opts.placeholder;
            const aux_payload: []const u8 = if (opts.syntax_lang == .ansi_spans) opts.ansi_style_bytes else eff_ph;
            const select_all_native = (self.native_select_all_wid == resolved.wid);
            const vhash = if (native_mode)
                hashValueFields(.{
                    final_slice,
                    aux_payload,
                    opts.borderless,
                    opts.use_body_font,
                    opts.read_only,
                    opts.word_wrap,
                    opts.show_line_numbers,
                    @backingInt(opts.syntax_lang),
                    apply_selection_native,
                    latched_anchor,
                    latched_cursor,
                    self.focused_id == resolved.wid,
                    select_all_native,
                    occluded_hybrid,
                })
            else
                hashValueFields(.{
                    final_slice,
                    aux_payload,
                    st.cursor,
                    st.anchor,
                    st.scroll_line,
                    opts.borderless,
                    opts.use_body_font,
                    opts.read_only,
                    opts.word_wrap,
                    opts.show_line_numbers,
                    @backingInt(opts.syntax_lang),
                    self.focused_id == resolved.wid,
                    self.hot_id == resolved.wid,
                    occluded_hybrid,
                });
            if (self.reconciler != null) {
                self.recordReconcilerWidget(resolved.wid, r, vhash);
            }
            if (native_mode or occluded_hybrid) {
                const sel_lo = if (apply_selection_native) @min(latched_anchor, latched_cursor) else @min(st.anchor, st.cursor);
                const sel_hi = if (apply_selection_native) @max(latched_anchor, latched_cursor) else @max(st.anchor, st.cursor);
                self.emitNativeWidget((graphics.NativeWidgetDesc{
                    .wid = resolved.wid,
                    .kind = .text_view,
                    .font_role = text_role,
                    .syntax_lang = @backingInt(opts.syntax_lang),
                    .font_size = self.font_sizes.sizeForRole(text_role),
                    .flags = .{
                        .borderless = opts.borderless,
                        .focused = !occluded_hybrid and (self.focused_id == resolved.wid),
                        .hidden = occluded_hybrid,
                        .in_overlay = self.in_overlay,
                        .select_all_on_focus = !occluded_hybrid and select_all_native,
                        .read_only = opts.read_only,
                        .word_wrap = opts.word_wrap,
                        .show_line_numbers = opts.show_line_numbers,
                        .apply_selection = !occluded_hybrid and apply_selection_native,
                    },
                    .bounds = r,
                    .clip_rect = self.activeClipRect(),
                    .corner_radius = 6.0,
                    .bg_color = self.theme.bg_canvas,
                    .fg_color = self.theme.text_primary,
                    .border_color = self.theme.border_subtle,
                    .accent_color = self.theme.accent,
                    .z_order = if (self.in_overlay) 1 else 0,
                    .sel_start = sel_lo,
                    .sel_end = sel_hi,
                    .visual_hash = vhash,
                }).withText(final_slice).withAuxText(aux_payload));
            }
        }

        if (self.pass == .paint and self.select_all_wid == resolved.wid) {
            st.syncExternalLen(clamped_len);
            st.selectAll(clamped_len);
            self.select_all_wid = 0;
        }

        if (!native_mode and self.shouldPaint(r)) {
            const p = self.painter();
            const is_focused = (self.focused_id == resolved.wid);
            if (!opts.borderless) {
                p.fillRect(r, self.theme.bg_canvas, 6.0);
                p.strokeRect(r, if (is_focused) self.theme.accent else self.theme.border_subtle, if (is_focused) 1.4 else 1.0, 6.0);
            }

            const save_clip = p.save();
            defer p.restoreToCount(save_clip);
            const clip_inset: f32 = if (opts.borderless) 1.0 else 4.0;
            p.clipRect(Rect.ltrb(r.left + clip_inset, r.top + 1.0, r.right - clip_inset, r.bottom - 1.0));

            const slice = buf[0..@min(len.*, buf.len)];
            const eff_placeholder = if (placeholder.len > 0) placeholder else opts.placeholder;
            const text_left = r.left + painter_gutter_w + pad_x;

            if (opts.show_line_numbers and painter_gutter_w > 0.0) {
                const gutter_rect = Rect.xywh(r.left, r.top, painter_gutter_w, r.bottom - r.top);
                p.fillRect(gutter_rect, self.theme.bg_panel, 0.0);
                p.fillRect(Rect.xywh(r.left + painter_gutter_w - 1.0, r.top, 1.0, r.bottom - r.top), self.theme.border_subtle, 0.0);
            }

            if (slice.len == 0) {
                if (opts.show_line_numbers and painter_gutter_w > 0.0) {
                    p.drawText(.mono, "1", r.left + 12.0, first_baseline_y, self.theme.text_muted);
                }
                if (eff_placeholder.len > 0) {
                    p.drawText(.body, eff_placeholder, text_left, first_baseline_y, self.theme.text_muted);
                }
                if (is_focused and !opts.read_only) {
                    const caret_x = text_left;
                    const caret_y = r.top + pad_y;
                    if (self.platform_ctx) |pctx| {
                        pctx.ime_cursor_x = caret_x;
                        pctx.ime_cursor_y = caret_y;
                        pctx.ime_cursor_h = line_h - 1.0;
                    }
                    p.fillRect(Rect.xywh(caret_x, caret_y, 2.0, @max(14.0, line_h - 2.0)), self.theme.accent_hover, 1.0);
                }
            } else {
                const vline_count = self.computeWrappedLines(slice, text_font, max_line_w, &vlines);
                const max_scroll = if (vline_count > max_vis_lines) vline_count - max_vis_lines else 0;
                const start_line = @min(@as(usize, st.scroll_line), max_scroll);
                const vis_count = @min(max_vis_lines, vline_count - start_line);

                var cur_line_num: usize = 1;
                if (opts.show_line_numbers) {
                    for (slice[0..@min(vlines[start_line].hard_start, slice.len)]) |b| {
                        if (b == '\n') cur_line_num += 1;
                    }
                }
                const bg_r: u32 = Color.getR(self.theme.bg_canvas);
                const bg_g: u32 = Color.getG(self.theme.bg_canvas);
                const bg_b: u32 = Color.getB(self.theme.bg_canvas);
                const bg_is_dark = (bg_r * 299 + bg_g * 587 + bg_b * 114) < 128_000;
                const syn_pal = graphics.SyntaxPalette.forTheme(bg_is_dark);

                const has_sel = is_focused and st.hasSelection();
                const sel_s = st.selStart();
                const sel_e = st.selEnd();

                for (0..vis_count) |vi| {
                    const vl = vlines[start_line + vi];
                    const line_str = slice[vl.start..vl.end];
                    const by = first_baseline_y + @as(f32, @floatFromInt(vi)) * line_h;
                    const row_top = r.top + pad_y + @as(f32, @floatFromInt(vi)) * line_h;

                    if (opts.show_line_numbers and painter_gutter_w > 0.0 and vl.start == vl.hard_start) {
                        var ln_buf: [16]u8 = undefined;
                        const ln_str = std.fmt.bufPrint(&ln_buf, "{d}", .{cur_line_num}) catch "";
                        if (ln_str.len > 0) {
                            const ln_w = p.measureText(.mono, ln_str);
                            const ln_x = @max(r.left + 3.0, (r.left + painter_gutter_w - 8.0) - ln_w);
                            p.drawText(.mono, ln_str, ln_x, by, self.theme.text_muted);
                        }
                    }
                    if (vl.is_hard_end) cur_line_num += 1;

                    if (has_sel) {
                        const line_sel_end_limit = if (vl.is_hard_end and vl.end < slice.len and slice[vl.end] == '\n') vl.end + 1 else vl.end;
                        if (sel_e > vl.start and sel_s < line_sel_end_limit) {
                            const s0 = @max(sel_s, vl.start) - vl.start;
                            const s1 = @min(sel_e, vl.end) - vl.start;
                            const x0 = text_left + (if (s0 > 0) p.measureText(text_role, line_str[0..s0]) else 0.0);
                            var x1 = text_left + (if (s1 > 0) p.measureText(text_role, line_str[0..s1]) else 0.0);
                            if (sel_e > vl.end and vl.is_hard_end) x1 += 6.0;
                            p.fillRect(Rect.ltrb(x0, @round(row_top), @max(x0 + 2.0, x1), @round(row_top + line_h)), Color.argb(95, 56, 139, 253), 0.0);
                        }
                    }

                    if (line_str.len > 0) {
                        if (opts.syntax_lang == .plain) {
                            p.drawText(text_role, line_str, text_left, by, self.theme.text_primary);
                        } else if (opts.syntax_lang == .ansi_spans) {
                            const span_size = @sizeOf(graphics.AnsiStyleSpan);
                            const span_count = opts.ansi_style_bytes.len / span_size;
                            var draw_pos: usize = 0;
                            var draw_x: f32 = text_left;
                            for (0..span_count) |si| {
                                const off = si * span_size;
                                const sp = std.mem.bytesToValue(graphics.AnsiStyleSpan, opts.ansi_style_bytes[off..][0..span_size]);
                                if (@as(usize, sp.end) <= vl.start) continue;
                                if (@as(usize, sp.start) >= vl.end) break;
                                const s_idx = @max(@as(usize, sp.start), vl.start) - vl.start;
                                const e_idx = @min(@as(usize, sp.end), vl.end) - vl.start;
                                if (s_idx > draw_pos) {
                                    const gap = line_str[draw_pos..s_idx];
                                    p.drawText(text_role, gap, draw_x, by, self.theme.text_primary);
                                    draw_x += p.measureText(text_role, gap);
                                }
                                if (e_idx > s_idx) {
                                    const seg = line_str[s_idx..e_idx];
                                    const seg_w = p.measureText(text_role, seg);
                                    if ((sp.bg >> 24) > 0) {
                                        p.fillRect(Rect.ltrb(draw_x, @round(row_top), draw_x + seg_w, @round(row_top + line_h)), sp.bg, 0.0);
                                    }
                                    const fg_col = if ((sp.fg >> 24) > 0)
                                        graphics.adaptAnsiFgForTheme(sp.fg, (sp.bg >> 24) > 0, bg_is_dark)
                                    else
                                        self.theme.text_primary;
                                    p.drawText(text_role, seg, draw_x, by, fg_col);
                                    draw_x += seg_w;
                                    draw_pos = e_idx;
                                }
                            }
                            if (draw_pos < line_str.len) {
                                p.drawText(text_role, line_str[draw_pos..], draw_x, by, self.theme.text_primary);
                            }
                        } else {
                            var syn_tok = graphics.SyntaxTokenizer.init(line_str, opts.syntax_lang);
                            var draw_pos: usize = 0;
                            var draw_x: f32 = text_left;
                            while (syn_tok.next()) |sp| {
                                const s_idx = @min(@as(usize, sp.start), line_str.len);
                                const e_idx = @min(@as(usize, sp.end), line_str.len);
                                if (s_idx > draw_pos) {
                                    const gap = line_str[draw_pos..s_idx];
                                    p.drawText(text_role, gap, draw_x, by, self.theme.text_primary);
                                    draw_x += p.measureText(text_role, gap);
                                }
                                if (e_idx > s_idx) {
                                    const seg = line_str[s_idx..e_idx];
                                    p.drawText(text_role, seg, draw_x, by, syn_pal.colorFor(sp.kind, self.theme.text_primary));
                                    draw_x += p.measureText(text_role, seg);
                                }
                                draw_pos = e_idx;
                            }
                            if (draw_pos < line_str.len) {
                                p.drawText(text_role, line_str[draw_pos..], draw_x, by, self.theme.text_primary);
                            }
                        }
                    }
                }

                if (is_focused and !opts.read_only) {
                    const cur_clamped = @min(@as(usize, st.cursor), slice.len);
                    const cur_vi = findVisualLineForOffset(vlines[0..vline_count], cur_clamped);
                    if (cur_vi >= start_line and cur_vi < start_line + vis_count) {
                        const vl = vlines[cur_vi];
                        const rel_vi = cur_vi - start_line;
                        const prefix_len = @min(cur_clamped - vl.start, vl.end - vl.start);
                        const prefix_w = if (prefix_len > 0) p.measureText(text_role, slice[vl.start .. vl.start + prefix_len]) else 0.0;
                        const caret_x = @min(r.right - 6.0, text_left + 0.5 + prefix_w);
                        const caret_y = r.top + pad_y + @as(f32, @floatFromInt(rel_vi)) * line_h;
                        if (self.platform_ctx) |pctx| {
                            pctx.ime_cursor_x = caret_x;
                            pctx.ime_cursor_y = caret_y;
                            pctx.ime_cursor_h = line_h - 1.0;
                        }
                        p.fillRect(Rect.xywh(caret_x, caret_y, 2.0, @max(14.0, line_h - 2.0)), self.theme.accent_hover, 1.0);
                    }
                }

                if (vline_count > max_vis_lines) {
                    const track_h = @max(12.0, (r.bottom - r.top) - 4.0);
                    const thumb_h = @max(10.0, track_h * (@as(f32, @floatFromInt(max_vis_lines)) / @as(f32, @floatFromInt(vline_count))));
                    const scroll_ratio = if (max_scroll > 0)
                        @as(f32, @floatFromInt(start_line)) / @as(f32, @floatFromInt(max_scroll))
                    else
                        0.0;
                    const thumb_y = r.top + 2.0 + (track_h - thumb_h) * scroll_ratio;
                    p.fillRect(Rect.xywh(r.right - 3.5, thumb_y, 2.5, thumb_h), Color.argb(110, 110, 118, 129), 1.25);
                }
            }
        }
        if (!native_mode and self.pass == .paint and st.ctx_menu_open) {
            _ = self.handleTextInputContextMenu(resolved.wid, st, buf, len, true, opts.allow_image_paste);
        }

        return res;
    }

    // ========================================================================
    // Markdown Renderer Component (`markdown` / `markdownEx`)
    // ========================================================================

    /// Renders a Markdown document into the active layout container with default options.
    pub fn markdown(self: *Context, source: []const u8) void {
        _ = markdown_mod.render(self, source, .{});
    }

    /// Renders a Markdown document with custom typography/display options and returns
    /// interaction metadata (such as hovered or clicked link URLs).
    pub fn markdownEx(self: *Context, source: []const u8, options: MarkdownOptions) MarkdownResult {
        return markdown_mod.render(self, source, options);
    }

    /// Renders a rounded chat/comment bubble with word-wrapped inline Markdown spans.
    pub fn markdownBubble(self: *Context, source: []const u8, options: MarkdownBubbleOptions) MarkdownResult {
        return markdown_mod.renderBubble(self, source, options);
    }

    /// Renders a full interactive Markdown Document Viewer with toolbar, collapsible outline rail,
    /// readable prose column width toggle, zoom controls, source sync, and hovered-link pill.
    pub fn markdownViewer(
        self: *Context,
        widget_id_str: []const u8,
        width: f32,
        height: f32,
        source: []const u8,
        view_state: *MarkdownViewState,
        options: MarkdownViewerOptions,
    ) MarkdownViewerResult {
        return markdown_mod.renderViewer(self, widget_id_str, width, height, source, view_state, options);
    }

    // ========================================================================
    // Text & Code Editor Component (`codeEditor` / `textEditor`)
    // ========================================================================

    /// Renders an interactive multi-line Code / Text Editor with syntax highlighting,
    /// line numbers, indentation guides, selection, undo/redo, and optional minimap.
    pub fn codeEditor(
        self: *Context,
        widget_id_str: []const u8,
        width: f32,
        height: f32,
        editor_state: anytype,
        options: CodeEditorOptions,
    ) CodeEditorResult {
        return code_editor_mod.render(self, widget_id_str, width, height, editor_state, options);
    }

    /// Renders a clean multi-line Plain Text Editor (without minimap or code syntax highlighting by default).
    pub fn textEditor(
        self: *Context,
        widget_id_str: []const u8,
        width: f32,
        height: f32,
        editor_state: anytype,
    ) CodeEditorResult {
        return code_editor_mod.render(self, widget_id_str, width, height, editor_state, .{
            .language = .plain,
            .show_minimap = false,
            .show_indent_guides = false,
            .syntax_highlight = false,
            .auto_close_pairs = false,
        });
    }

    /// Renders a reusable multi-line dual-backend text editor backed by native AppKit `NSTextView`
    /// in `.native`/`.hybrid` modes and `Painter`/Skia in `.skia`/PNG export modes.
    pub fn nativeTextEditor(
        self: *Context,
        raw_id: []const u8,
        buf: []u8,
        len: *usize,
        options: TextEditorOptions,
    ) TextEditorResult {
        return text_editor_mod.render(self, raw_id, buf, len, options);
    }

    /// Convenience wrapper around `nativeTextEditor` for a `platform.InlineString(capacity)` or `TextEditorBuffer(N)` pointer.
    pub fn nativeTextEditorInline(
        self: *Context,
        raw_id: []const u8,
        inline_str: anytype,
        options: TextEditorOptions,
    ) TextEditorResult {
        return text_editor_mod.render(self, raw_id, &inline_str.buf, &inline_str.len, options);
    }

    /// Resolves the inner `NSTextView` / `textAreaEx` widget ID for `nativeTextEditor` / `nativeTextEditorInline`.
    pub fn resolveNativeTextEditorBodyWid(self: *Context, raw_id: []const u8) WidgetId {
        return text_editor_mod.resolveBodyWid(self, raw_id);
    }

    /// Renders a PTY-backed VT100 / xterm Virtual Terminal Emulator (`VTerm`) into the active container.
    pub fn vterm(
        self: *Context,
        widget_id_str: []const u8,
        width: f32,
        height: f32,
        vt: *VTerm,
        font_override: ?Font,
    ) bool {
        return vterm_mod.render(self, widget_id_str, width, height, vt, font_override);
    }

    /// Parses `(raw_bytes, file_path)` once per frame in `self.arena` during `Pass.input` and reuses
    /// the cached `*const PdfDocumentData` during `Pass.paint` across up to 4 concurrent PDF documents.
    pub fn parsePdfCached(self: *Context, raw_bytes: []const u8, file_path: []const u8) *const PdfDocumentData {
        self.pdf_cache_tick +%= 1;
        for (&self.pdf_cache_slots) |*slot| {
            if (slot.data) |cached| {
                if (slot.bytes_ptr == raw_bytes.ptr and
                    slot.bytes_len == raw_bytes.len and
                    slot.path_ptr == file_path.ptr and
                    slot.path_len == file_path.len)
                {
                    slot.last_used_tick = self.pdf_cache_tick;
                    return cached;
                }
            }
        }
        const parsed = self.arena.create(PdfDocumentData) catch {
            const Static = struct {
                var empty: PdfDocumentData = .{};
            };
            return &Static.empty;
        };
        parsePdfDocument(raw_bytes, file_path, parsed);

        var victim_idx: usize = 0;
        var min_tick: u32 = std.math.maxInt(u32);
        for (self.pdf_cache_slots, 0..) |slot, idx| {
            if (slot.data == null) {
                victim_idx = idx;
                break;
            }
            if (slot.last_used_tick < min_tick) {
                min_tick = slot.last_used_tick;
                victim_idx = idx;
            }
        }
        self.pdf_cache_slots[victim_idx] = .{
            .bytes_ptr = raw_bytes.ptr,
            .bytes_len = raw_bytes.len,
            .path_ptr = file_path.ptr,
            .path_len = file_path.len,
            .data = parsed,
            .last_used_tick = self.pdf_cache_tick,
        };
        return parsed;
    }

    /// Renders an interactive PDF Document Viewer (`PdfViewState`) with CoreGraphics page rasterization,
    /// outline navigation rail, live search highlights, and text extraction inspector.
    pub fn pdfViewer(
        self: *Context,
        widget_id_str: []const u8,
        width: f32,
        height: f32,
        doc: *const PdfDocumentData,
        view: *PdfViewState,
        opts: PdfViewerOptions,
    ) PdfViewerResult {
        if (self.backend_mode == .native and !self.force_painter_fallback) {
            return self.emitNativeDocumentView(.pdf_view, widget_id_str, width, height, opts.file_path, opts.raw_bytes);
        }
        return pdf_viewer_mod.renderPdfViewer(self, widget_id_str, width, height, doc, view, opts);
    }

    /// Parses `(opts.raw_bytes, opts.file_path)` once per frame via `parsePdfCached` and renders the PDF Viewer.
    pub fn pdfViewerSource(
        self: *Context,
        widget_id_str: []const u8,
        width: f32,
        height: f32,
        view: *PdfViewState,
        opts: PdfViewerOptions,
    ) PdfViewerResult {
        if (self.backend_mode == .native and !self.force_painter_fallback) {
            return self.emitNativeDocumentView(.pdf_view, widget_id_str, width, height, opts.file_path, opts.raw_bytes);
        }
        const doc = self.parsePdfCached(opts.raw_bytes, opts.file_path);
        return pdf_viewer_mod.renderPdfViewer(self, widget_id_str, width, height, doc, view, opts);
    }

    /// Renders an interactive Image & Vector Viewer (`ImageViewState`) with zoom/pan controls,
    /// backdrop switcher, nearest/linear filter toggle, 90° rotation, and live pixel eyedropper.
    pub fn imageViewer(
        self: *Context,
        widget_id_str: []const u8,
        width: f32,
        height: f32,
        view: *ImageViewState,
        opts: ImageViewerOptions,
    ) ImageViewerResult {
        if (self.backend_mode == .native and !self.force_painter_fallback) {
            const resolved = self.resolveIdAndLabel(widget_id_str);
            const r = self.nextRect(width, height);
            if (self.pass == .input and self.useNativeForSurface(r)) {
                const payload = if (opts.file_path.len == 0) opts.raw_bytes else "";
                const sample = opts.raw_bytes[0..@min(opts.raw_bytes.len, 64)];
                const vh = reconciler_mod.hashValueFields(.{ opts.file_path, opts.raw_bytes.len, sample, self.theme.bg_canvas });
                self.emitNativeWidget((graphics.NativeWidgetDesc{
                    .wid = resolved.wid,
                    .kind = .image_view,
                    .flags = .{ .in_overlay = self.in_overlay },
                    .bounds = r,
                    .clip_rect = self.activeClipRect(),
                    .bg_color = self.theme.bg_canvas,
                    .z_order = if (self.in_overlay) 1 else 0,
                    .visual_hash = vh,
                }).withText(opts.file_path).withAuxText(payload));
            }
            return .{};
        }
        return image_viewer_mod.renderImageViewer(self, widget_id_str, width, height, view, opts);
    }

    fn emitNativeDocumentView(
        self: *Context,
        kind: graphics.NativeWidgetKind,
        widget_id_str: []const u8,
        width: f32,
        height: f32,
        file_path: []const u8,
        raw_bytes: []const u8,
    ) PdfViewerResult {
        const resolved = self.resolveIdAndLabel(widget_id_str);
        const r = self.nextRect(width, height);
        if (self.pass == .input and self.useNativeForSurface(r)) {
            const payload = if (file_path.len == 0) raw_bytes else "";
            const sample = raw_bytes[0..@min(raw_bytes.len, 64)];
            const vh = reconciler_mod.hashValueFields(.{ kind, file_path, raw_bytes.len, sample, self.theme.bg_canvas });
            self.emitNativeWidget((graphics.NativeWidgetDesc{
                .wid = resolved.wid,
                .kind = kind,
                .flags = .{ .in_overlay = self.in_overlay },
                .bounds = r,
                .clip_rect = self.activeClipRect(),
                .bg_color = self.theme.bg_canvas,
                .z_order = if (self.in_overlay) 1 else 0,
                .visual_hash = vh,
            }).withText(file_path).withAuxText(payload));
        }
        return .{};
    }

    /// Renders an interactive Two-Phase Audio Player (`AudioPlayerState`) with waveform visualizer,
    /// spectrum bars, VU meters, timeline scrubber, and transport controls.
    pub fn audioPlayer(
        self: *Context,
        widget_id_str: []const u8,
        width: f32,
        height: f32,
        view: *AudioPlayerState,
        opts: AudioPlayerOptions,
    ) AudioPlayerResult {
        return audio_player_mod.renderAudioPlayer(self, widget_id_str, width, height, view, opts);
    }

    /// Renders an interactive Two-Phase Video Player (`VideoPlayerState`) with aspect-ratio viewport,
    /// frame extraction, timeline scrubber, frame stepping, and transport controls.
    pub fn videoPlayer(
        self: *Context,
        widget_id_str: []const u8,
        width: f32,
        height: f32,
        view: *VideoPlayerState,
        opts: VideoPlayerOptions,
    ) VideoPlayerResult {
        return video_player_mod.renderVideoPlayer(self, widget_id_str, width, height, view, opts);
    }

    pub fn appSimulator(
        self: *Context,
        widget_id_str: []const u8,
        width: f32,
        height: f32,
        sim: *AppSimulatorState,
        opts: AppSimulatorOptions,
    ) AppSimulatorResult {
        return app_simulator_mod.renderAppSimulator(self, widget_id_str, width, height, sim, opts);
    }

    // ========================================================================
    // Recursive Binary Split Tree & 5-Zone Docking (`splitTree` / `dock_mod`)
    // ========================================================================

    /// Recursively lays out a `SplitTree` with interactive `splitterSash` handles at every internal branch.
    pub fn splitTree(
        self: *Context,
        tree: anytype,
        height: f32,
        min_ratio: f32,
        max_ratio: f32,
        ctx: anytype,
        comptime buildLeafFn: fn (@TypeOf(ctx), usize, usize, Size, f32) void,
    ) void {
        dock_mod.renderSplitTree(self, tree, height, min_ratio, max_ratio, ctx, buildLeafFn);
    }

    /// Recursively lays out a `SplitTree` with configurable `SplitTreeOptions` (including optional vertical sash).
    pub fn splitTreeEx(
        self: *Context,
        tree: anytype,
        height: f32,
        opts: SplitTreeOptions,
        ctx: anytype,
        comptime buildLeafFn: fn (@TypeOf(ctx), usize, usize, Size, f32) void,
    ) void {
        dock_mod.renderSplitTreeEx(self, tree, height, opts, ctx, buildLeafFn);
    }

    /// Hit-tests the current mouse position against `pane_rects` to detect a 5-zone dock drop target.
    pub fn detectDockDropTarget(
        self: *const Context,
        pane_rects: []const c.sk_rect_t,
        header_height: f32,
        source_pane: usize,
    ) ?DockDropTarget {
        return dock_mod.detectDockDropTarget(self.mouse_x, self.mouse_y, pane_rects, header_height, source_pane);
    }

    /// Renders a translucent accent highlight rectangle for a dock drop target zone.
    pub fn drawDockDropPreview(self: *Context, preview_rect: c.sk_rect_t) void {
        dock_mod.drawDockDropPreview(self, preview_rect);
    }

    /// Renders a floating ghost tab pill next to the mouse cursor while dragging a tab.
    pub fn drawDragGhostPill(self: *Context, label_text: []const u8, dot_color: u32) void {
        dock_mod.drawDragGhostPill(self, label_text, dot_color);
    }

    // ========================================================================
    // Declarative Overlays, Prompt Modals, Action Context Menus & Status Segments (`overlays_mod`)
    // ========================================================================

    /// Ensures focus is trapped inside `input_wid` when a modal overlay is open.
    pub fn ensureOverlayInputFocus(
        self: *Context,
        input_wid: WidgetId,
        legacy_alias_ids: []const WidgetId,
    ) void {
        overlays_mod.ensureOverlayInputFocus(self, input_wid, legacy_alias_ids);
    }

    /// Renders a complete floating text-input prompt modal and returns `.none`, `.confirmed`, or `.cancelled`.
    pub fn promptModal(
        self: *Context,
        comptime capacity: usize,
        id_scope: []const u8,
        modal_rect: c.sk_rect_t,
        buf: *platform.InlineString(capacity),
        config: PromptModalConfig,
    ) PromptModalResult {
        return overlays_mod.promptModal(self, capacity, id_scope, modal_rect, buf, config);
    }

    /// Renders an interactive file & folder picker modal with live directory listing,
    /// quick navigation (`↑ Up`, `~ Home`, `. CWD`), keyboard navigation (`Up`/`Down`/`Tab`/`Enter`/`Esc`),
    /// and returns `.none`, `.confirmed`, or `.cancelled`.
    pub fn filePickerModal(
        self: *Context,
        comptime capacity: usize,
        id_scope: []const u8,
        modal_rect: c.sk_rect_t,
        buf: *platform.InlineString(capacity),
        selected_idx: *usize,
        config: FilePickerModalConfig,
    ) PromptModalResult {
        return overlays_mod.filePickerModal(self, capacity, id_scope, modal_rect, buf, selected_idx, config);
    }

    /// Registers a full-window blocking overlay behind an active context menu.
    pub fn blockContextMenuBackdrop(self: *Context, menu_state: *const ContextMenuState) void {
        overlays_mod.blockContextMenuBackdrop(self, menu_state);
    }

    /// Renders an inline top-anchored Find Bar with match count badge and action buttons.
    pub fn findBar(self: *Context, query_buf: anytype, config: FindBarConfig) FindBarResult {
        return overlays_mod.findBar(self, query_buf, config);
    }

    /// Begins a floating searchable overlay card with optional focus capture and outside-click detection.
    pub fn beginSearchableOverlay(
        self: *Context,
        rect: c.sk_rect_t,
        config: SearchableOverlayConfig,
    ) SearchableOverlay {
        return overlays_mod.beginSearchableOverlay(self, rect, config);
    }

    /// Renders a typed-action right-click context menu and returns the clicked `?Action` enum tag.
    pub fn contextMenuActions(
        self: *Context,
        comptime Action: type,
        id_str: []const u8,
        state_or_anchor: anytype,
        action_items: []const ActionMenuItem(Action),
    ) ?Action {
        return overlays_mod.contextMenuActions(self, Action, id_str, state_or_anchor, action_items);
    }

    /// Renders a status bar dot + monospace text indicator segment.
    pub fn statusDotIndicator(self: *Context, dot_color: u32, text: []const u8, text_color: ?u32) void {
        overlays_mod.statusDotIndicator(self, dot_color, text, text_color);
    }

    /// Renders a monospace status bar text segment.
    pub fn statusTextSegment(self: *Context, text: []const u8, text_color: ?u32) void {
        overlays_mod.statusTextSegment(self, text, text_color);
    }

    // ========================================================================
    // Cross-Platform Window Chrome, Safe Areas & Menu Bars (`window_chrome_mod`)
    // ========================================================================

    /// Consumes and fills a bottom safe-area inset strip when `safe_bottom > 0`.
    pub fn safeAreaBottomBar(self: *Context, safe_bottom: f32, bg_color: u32) void {
        window_chrome_mod.safeAreaBottomBar(self, safe_bottom, bg_color);
    }

    /// Renders custom Windows Minimize / Maximize / Close caption buttons flush to the right of `bar_rect`.
    pub fn windowsCaptionButtons(self: *Context, bar_rect: c.sk_rect_t, button_h: f32) void {
        window_chrome_mod.windowsCaptionButtons(self, bar_rect, button_h);
    }

    /// Renders Windows caption buttons only on non-fullscreen Windows builds, returning reserved width.
    pub fn windowsCaptionButtonsIfNeeded(self: *Context, bar_rect: c.sk_rect_t, button_h: f32) f32 {
        return window_chrome_mod.windowsCaptionButtonsIfNeeded(self, bar_rect, button_h);
    }

    /// Renders an interactive vector icon button inside `bar_rect`.
    pub fn titlebarIconButton(
        self: *Context,
        wid_label: []const u8,
        icon: Icon,
        r: c.sk_rect_t,
        damage_r: c.sk_rect_t,
        active: bool,
    ) bool {
        return window_chrome_mod.titlebarIconButton(self, wid_label, icon, r, damage_r, active);
    }

    /// Renders a top-level titlebar menu bar (`File`, `Edit`, `View`, ...) with hover-switching when open.
    pub fn menuBar(
        self: *Context,
        comptime Target: type,
        items: []const MenuBarItem(Target),
        active_open_target: ?Target,
        start_x: f32,
        inner_top: f32,
        inner_h: f32,
        bar_rect: c.sk_rect_t,
        out_end_x: ?*f32,
    ) MenuBarAction(Target) {
        return window_chrome_mod.menuBar(
            self,
            Target,
            items,
            active_open_target,
            start_x,
            inner_top,
            inner_h,
            bar_rect,
            out_end_x,
        );
    }

    // ========================================================================
    // Plain-Text Wrapping, Virtualized Lists & Reusable Cards (`virtual_list_mod` / `cards_mod`)
    // ========================================================================

    pub fn wrapText(self: *Context, font_or_ptr: anytype, text: []const u8, max_width: f32) []const []const u8 {
        return virtual_list_mod.wrapPlainText(self, font_or_ptr, text, max_width);
    }

    pub fn wrappedLabel(self: *Context, text: []const u8, opts: WrappedLabelOptions) void {
        virtual_list_mod.wrappedLabel(self, text, opts);
    }

    pub fn inlineStepRow(
        self: *Context,
        icon: []const u8,
        icon_color: u32,
        label_text: []const u8,
        right_badge: []const u8,
    ) void {
        cards_mod.inlineStepRow(self, icon, icon_color, label_text, right_badge);
    }

    pub fn inlineStepRowEx(
        self: *Context,
        raw_id: []const u8,
        icon: []const u8,
        icon_color: u32,
        label_text: []const u8,
        right_badge: []const u8,
    ) InlineStepRowResult {
        return cards_mod.inlineStepRowEx(self, raw_id, icon, icon_color, label_text, right_badge);
    }

    pub fn inlineStepRowRich(
        self: *Context,
        raw_id: []const u8,
        opts: StepRowOptions,
    ) StepRowResult {
        return cards_mod.inlineStepRowRich(self, raw_id, opts);
    }

    pub fn thinkingDisclosure(
        self: *Context,
        id_key: []const u8,
        idx: usize,
        preview_title: []const u8,
        body_text: []const u8,
        default_open: bool,
    ) void {
        cards_mod.thinkingDisclosure(self, id_key, idx, preview_title, body_text, default_open);
    }

    pub fn thinkingDisclosureEx(
        self: *Context,
        id_key: []const u8,
        idx: usize,
        preview_title: []const u8,
        body_text: []const u8,
        default_open: bool,
        opts: ThinkingDisclosureOptions,
    ) ThinkingDisclosureResult {
        return cards_mod.thinkingDisclosureEx(self, id_key, idx, preview_title, body_text, default_open, opts);
    }

    pub fn commandExecutionCard(
        self: *Context,
        id_key: []const u8,
        idx: usize,
        cmd_line: []const u8,
        output_body: []const u8,
        status: CommandCardStatus,
    ) CommandCardAction {
        return cards_mod.commandExecutionCard(self, id_key, idx, cmd_line, output_body, status);
    }

    pub fn commandExecutionCardEx(
        self: *Context,
        id_key: []const u8,
        idx: usize,
        cmd_line: []const u8,
        output_body: []const u8,
        status: CommandCardStatus,
        opts: CommandCardOptions,
    ) CommandCardResult {
        return cards_mod.commandExecutionCardEx(self, id_key, idx, cmd_line, output_body, status, opts);
    }

    pub fn selectableOptionCard(
        self: *Context,
        id_str: []const u8,
        opt_label: []const u8,
        is_recommended: bool,
        is_selected: bool,
        is_multi: bool,
        max_text_w: f32,
    ) bool {
        return cards_mod.selectableOptionCard(self, id_str, opt_label, is_recommended, is_selected, is_multi, max_text_w);
    }

    pub fn menuItemWithSubtrigger(
        self: *Context,
        id_str: []const u8,
        label_text: []const u8,
        selected: bool,
        subtrigger_label: ?[]const u8,
        subtrigger_open: bool,
    ) SplitMenuItemResult {
        return cards_mod.menuItemWithSubtrigger(self, id_str, label_text, selected, subtrigger_label, subtrigger_open);
    }

    pub fn attachmentGallery(
        self: *Context,
        id_prefix: []const u8,
        items: []const AttachmentDisplayItem,
        opts: AttachmentStripOptions,
    ) ?usize {
        return cards_mod.attachmentGallery(self, id_prefix, items, opts);
    }

    pub fn emptyStateHero(
        self: *Context,
        rect: layout_mod.Rect,
        title: []const u8,
        subtitle: []const u8,
        hint: ?[]const u8,
    ) void {
        cards_mod.emptyStateHero(self, rect, title, subtitle, hint);
    }

    // ========================================================================
    // Interactive 2D Canvas Stage (`stage_mod`) & Property Inspector / Toasts (`inspector_mod`)
    // ========================================================================

    pub fn beginCanvasStage(
        self: *Context,
        id_str: []const u8,
        vp: *Viewport2DState,
        opts: CanvasStageOptions,
    ) CanvasStageScope {
        return stage_mod.beginCanvasStage(self, id_str, vp, opts);
    }

    pub fn dragFloat(
        self: *Context,
        label_str: []const u8,
        value: *f32,
        speed: f32,
        min_val: f32,
        max_val: f32,
        decimals: u8,
    ) bool {
        return inspector_mod.dragFloat(self, label_str, value, speed, min_val, max_val, decimals);
    }

    pub fn segmentedControl(
        self: *Context,
        comptime EnumT: type,
        id_str: []const u8,
        value: *EnumT,
    ) bool {
        return inspector_mod.segmentedControl(self, EnumT, id_str, value);
    }

    pub fn segmentedControlLabels(
        self: *Context,
        id_str: []const u8,
        labels: []const []const u8,
        selected_idx: *usize,
    ) bool {
        return inspector_mod.segmentedControlLabels(self, id_str, labels, selected_idx);
    }

    pub fn colorSwatchPicker(
        self: *Context,
        id_str: []const u8,
        color: *u32,
        presets: []const u32,
    ) bool {
        return inspector_mod.colorSwatchPicker(self, id_str, color, presets);
    }

    pub fn animateFloat(
        self: *Context,
        id_str: []const u8,
        target: f32,
        lerp_factor: f32,
    ) f32 {
        return inspector_mod.animateFloat(self, id_str, target, lerp_factor);
    }

    pub fn renderToasts(
        self: *Context,
        comptime cap: usize,
        queue: *ToastQueue(cap),
        viewport_rect: layout_mod.Rect,
    ) void {
        inspector_mod.renderToasts(self, cap, queue, viewport_rect);
    }

    /// Renders a virtualized, sortable, column-resizable multi-column DataGrid.
    pub fn dataGrid(
        self: *Context,
        comptime max_cols: usize,
        id_str: []const u8,
        grid_state: *DataGridState(max_cols),
        columns: []const DataGridColumn,
        row_count: usize,
        row_height: f32,
        ctx: anytype,
        comptime cellTextFn: anytype,
    ) DataGridResult {
        return data_grid_mod.renderDataGrid(self, max_cols, id_str, grid_state, columns, row_count, row_height, ctx, cellTextFn);
    }

    // ========================================================================
    // Skia-Accelerated Charts & Sparklines (`charts_mod`) & 2D Node Graph (`node_graph_mod`)
    // ========================================================================

    pub fn sparkline(
        self: *Context,
        id_str: []const u8,
        values: []const f32,
        opts: SparklineOptions,
    ) void {
        charts_mod.sparkline(self, id_str, values, opts);
    }

    pub fn lineChart(
        self: *Context,
        id_str: []const u8,
        series: []const ChartSeries,
        opts: LineChartOptions,
    ) LineChartResult {
        return charts_mod.lineChart(self, id_str, series, opts);
    }

    pub fn barChart(
        self: *Context,
        id_str: []const u8,
        items: []const BarChartItem,
        opts: BarChartOptions,
    ) ?usize {
        return charts_mod.barChart(self, id_str, items, opts);
    }

    pub fn nodeGraph(
        self: *Context,
        comptime max_nodes: usize,
        id_str: []const u8,
        state: *NodeGraphState(max_nodes),
        nodes: []const GraphNode,
        edges: []const GraphEdge,
        opts: NodeGraphOptions,
    ) NodeGraphResult {
        return node_graph_mod.nodeGraph(self, max_nodes, id_str, state, nodes, edges, opts);
    }

    /// Draws subtle vertical indent guide lines at each ancestor depth level inside `row_rect`
    /// when `self.shouldPaint(row_rect)`.
    pub fn drawTreeIndentGuides(
        self: *Context,
        row_rect: layout_mod.Rect,
        depth: usize,
        base_pad: f32,
        step_px: f32,
    ) void {
        tree_view_mod.drawTreeIndentGuides(self, row_rect, depth, base_pad, step_px);
    }

    /// Renders an indented inline tree text-input row (for renaming or creating a folder/file)
    /// with optional leading badge/chevron, indent guides, auto-focus + select-all, and
    /// `Enter` submit / `Escape` or outside-click cancel detection.
    pub fn treeInlineInputRow(
        self: *Context,
        comptime cap: usize,
        id_str: []const u8,
        depth: usize,
        prefix_badge: []const u8,
        prefix_color: u32,
        buf: *platform.InlineString(cap),
        placeholder: []const u8,
        opts: TreeInlineInputOptions,
    ) TreeInlineInputAction {
        return tree_view_mod.treeInlineInputRow(self, cap, id_str, depth, prefix_badge, prefix_color, buf, placeholder, opts);
    }
};

pub const overlays_mod = @import("overlays.zig");
pub const window_chrome_mod = @import("window_chrome.zig");
pub const SafeAreaInsets = window_chrome_mod.SafeAreaInsets;
pub const effectiveTitlebarHeight = window_chrome_mod.effectiveTitlebarHeight;
pub const WindowsCaptionButtonWidth = window_chrome_mod.WindowsCaptionButtonWidth;
pub const WindowsCaptionTotalWidth = window_chrome_mod.WindowsCaptionTotalWidth;
pub const MenuBarItem = window_chrome_mod.MenuBarItem;
pub const MenuBarAction = window_chrome_mod.MenuBarAction;
pub const PromptModalConfig = overlays_mod.PromptModalConfig;
pub const PromptModalResult = overlays_mod.PromptModalResult;
pub const FilePickerModalConfig = overlays_mod.FilePickerModalConfig;
pub const ActionMenuItem = overlays_mod.ActionMenuItem;
pub const FindBarAction = overlays_mod.FindBarAction;
pub const FindBarConfig = overlays_mod.FindBarConfig;
pub const FindBarResult = overlays_mod.FindBarResult;
pub const SearchableOverlay = overlays_mod.SearchableOverlay;
pub const SearchableOverlayConfig = overlays_mod.SearchableOverlayConfig;
pub const SearchableOverlayItem = overlays_mod.SearchableOverlayItem;
pub const SearchableOverlayAction = overlays_mod.SearchableOverlayAction;

test {
    _ = layout_mod;
    _ = markdown_mod;
    _ = mermaid_mod;
    _ = code_editor_mod;
    _ = vterm_mod;
    _ = native_zsh_mod;
    _ = pdf_viewer_mod;
    _ = image_viewer_mod;
    _ = audio_player_mod;
    _ = video_player_mod;
    _ = dock_mod;
    _ = virtual_list_mod;
    _ = cards_mod;
    _ = stage_mod;
    _ = inspector_mod;
    _ = data_grid_mod;
    _ = charts_mod;
    _ = node_graph_mod;
    _ = tree_view_mod;
    _ = damage_mod;
    _ = icons_mod;
    _ = text_input_mod;
    _ = @import("text_cache.zig");
    _ = @import("overlays.zig");
    _ = @import("command_registry.zig");
    _ = app_runner_mod;
    _ = window_chrome_mod;
    _ = reconciler_mod;
}

test "DamageList: keeps disjoint dirty rects separate and culls middle widgets in shouldPaint" {
    const surface = try skia.Surface.initRasterN32Premul(1280, 800);
    defer surface.deinit();
    const paint = try Paint.init();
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

    const win_rect = Rect.xywh(0, 0, 1280, 800);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_rect, 0, 0, false, false, false);
    uic.markDirty(Rect.xywh(20, 20, 10, 18));
    uic.markDirty(Rect.xywh(1200, 760, 50, 18));
    uic.endPass();

    try std.testing.expectEqual(@as(usize, 2), uic.damage_list.len);
    try std.testing.expect(uic.dirtyArea() < 2500.0);

    uic.clip_damage = uic.dirty_rect;
    uic.pass = .paint;
    // Top-left and bottom-right widgets should paint, while center widget is culled!
    try std.testing.expect(uic.shouldPaint(Rect.xywh(18, 18, 20, 20)));
    try std.testing.expect(uic.shouldPaint(Rect.xywh(1195, 755, 60, 24)));
    try std.testing.expect(!uic.shouldPaint(Rect.xywh(500, 350, 200, 100)));
}

test "widget system layout, SkTextBlob cache, scroll box, and damage-rect calculation" {
    const surface = try skia.Surface.initRasterN32Premul(320, 240);
    defer surface.deinit();

    const paint = try Paint.init();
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

    var toggled = false;
    var slider_val: f32 = 0.5;

    // Frame 1: Mouse press at (50, 25) inside first button
    uic.beginFrame(arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 50, 25, true, true, false);
    const clicked_press = uic.button("btn_test", "Click Me", 120);
    _ = uic.toggle("tog_test", "Enable Feature", &toggled);
    _ = uic.slider("sld_test", "Amount", &slider_val, 0.0, 1.0);
    uic.endFrame();
    try std.testing.expect(!clicked_press);

    // Paint pass exercises cached SkTextBlob rendering
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 50, 25, true, true, false);
    _ = uic.button("btn_test", "Click Me", 120);
    _ = uic.toggle("tog_test", "Enable Feature", &toggled);
    _ = uic.slider("sld_test", "Amount", &slider_val, 0.0, 1.0);
    uic.endPass();

    // Frame 2: Mouse release at (50, 25) -> triggers button click and marks button dirty!
    _ = arena.reset(.retain_capacity);
    uic.beginFrame(arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 50, 25, false, false, true);
    const clicked_release = uic.button("btn_test", "Click Me", 120);
    uic.endFrame();
    try std.testing.expect(clicked_release);
    try std.testing.expect(uic.dirty_rect != null);

    // Frame 3: Scrollable container test with overflowing content
    _ = arena.reset(.retain_capacity);
    uic.scroll_dy = 0;
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 40, 40, false, false, false);
    _ = uic.beginScrollBox("scroll_test", 200, 100, .{ .padding = Padding.all(8), .gap = 8 });
    for (0..6) |_| {
        _ = uic.button("item_btn", "Row Item", 0);
    }
    uic.endScrollBox();
    uic.endPass();
    try std.testing.expect(uic.fallback_scroll_state.content_height > 100.0);

    // Frame 4: Scroll wheel down inside scroll box updates scroll_y and marks scroll box dirty
    _ = arena.reset(.retain_capacity);
    uic.scroll_dy = -30.0;
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 40, 40, false, false, false);
    _ = uic.beginScrollBox("scroll_test", 200, 100, .{ .padding = Padding.all(8), .gap = 8 });
    for (0..6) |_| {
        _ = uic.button("item_btn", "Row Item", 0);
    }
    uic.endScrollBox();
    uic.endPass();
    try std.testing.expectEqual(@as(f32, 30.0), uic.fallback_scroll_state.scroll_y);
    try std.testing.expect(uic.dirty_rect != null);

    // Frame 5: Declarative layout guards, scoped IDs, and high-level components
    _ = arena.reset(.retain_capacity);
    uic.scroll_dy = 0;
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 10, 10, false, false, false);
    {
        var r = uic.row(.{ .preset = .toolbar });
        defer r.end();

        var id1: u64 = 0;
        {
            var s1 = uic.scopedId("left_group");
            defer s1.end();
            id1 = uic.resolveIdAndLabel("Save##action").wid;
            _ = uic.btn("Save##action", .{ .w = .pixels(80) });
        }
        {
            var s2 = uic.scopedId("right_group");
            defer s2.end();
            const id2 = uic.resolveIdAndLabel("Save##action").wid;
            try std.testing.expect(id1 != id2);
        }
    }
    {
        var col = uic.column(.{ .w = .half, .preset = .panel_card });
        defer col.end();
        uic.sectionHeader("SETTINGS");
        _ = uic.checkbox("Auto Format", &toggled);
        _ = uic.sliderFloat("Zoom", &slider_val, 0.5, 2.0);
        _ = uic.listItem(.{ .label = "main.zig", .selected = true, .meta = "M" });
    }
    uic.endPass();

    // Frame 6: Horizontal scrolling container test (`scroll_dx` -> `scroll_x` & `content_width`)
    _ = arena.reset(.retain_capacity);
    uic.fallback_scroll_state = .{};
    uic.scroll_dx = 0;
    uic.scroll_dy = 0;
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 40, 40, false, false, false);
    {
        var h_scroll = uic.scrollPanel("h_scroll_test", .{
            .direction = .row,
            .w = .pixels(180),
            .h = .pixels(60),
            .gap = 8,
        });
        defer h_scroll.end();
        for (0..5) |i| {
            var item_id = uic.scopedId(i);
            defer item_id.end();
            _ = uic.btn("Stage", .{ .w = .pixels(90) });
        }
    }
    uic.endPass();
    try std.testing.expect(uic.fallback_scroll_state.content_width > 400.0);

    _ = arena.reset(.retain_capacity);
    uic.scroll_dx = -45.0;
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 40, 40, false, false, false);
    {
        var h_scroll = uic.scrollPanel("h_scroll_test", .{
            .direction = .row,
            .w = .pixels(180),
            .h = .pixels(60),
            .gap = 8,
        });
        defer h_scroll.end();
        for (0..5) |i| {
            var item_id = uic.scopedId(i);
            defer item_id.end();
            _ = uic.btn("Stage", .{ .w = .pixels(90) });
        }
    }
    uic.endPass();
    try std.testing.expectEqual(@as(f32, 45.0), uic.fallback_scroll_state.scroll_x);
    try std.testing.expect(uic.dirty_rect != null);

    // Frame 7: SplitPanes layout & interactive splitter sash resizing test
    _ = arena.reset(.retain_capacity);
    var split_ratio: f32 = 0.5;
    const SplitTestCtx = struct {
        uic: *Context,
        pane_widths: [2]f32 = .{ 0, 0 },
        fn buildPane(ctx: *@This(), idx: usize, w: Size, h: f32) void {
            var col = ctx.uic.column(.{ .w = w, .h = .pixels(h) });
            defer col.end();
            ctx.pane_widths[idx] = col.rect.right - col.rect.left;
        }
    };
    var split_ctx = SplitTestCtx{ .uic = &uic };

    // Press on splitter sash at x=159 (50% of 320w)
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 159, 100, true, true, false);
    uic.splitPanes("##test_split", false, 200.0, &split_ratio, 0.2, 0.8, &split_ctx, SplitTestCtx.buildPane);
    uic.endPass();
    try std.testing.expect(split_ctx.pane_widths[0] > 150.0 and split_ctx.pane_widths[0] < 160.0);
    try std.testing.expect(split_ctx.pane_widths[1] > 150.0 and split_ctx.pane_widths[1] < 160.0);

    // Drag splitter sash to x=224 (70% of 320w)
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 224, 100, true, false, false);
    uic.splitPanes("##test_split", false, 200.0, &split_ratio, 0.2, 0.8, &split_ctx, SplitTestCtx.buildPane);
    uic.endPass();
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), split_ratio, 0.02);

    // Frame 8: Scoped ID path matching & promoted framework widgets (chip, menuItem, circularActionButton, banner, markdownBubble)
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 10, 10, false, false, false);
    {
        var s_outer = uic.scopedId("vscode_workbench");
        defer s_outer.end();
        var s_inner = uic.scopedId("agy_agent_panel");
        defer s_inner.end();
        const actual_wid = uic.resolveIdAndLabel("##agy_prompt_input").wid;
        const path_wid = scopedIdPath(&.{ "vscode_workbench", "agy_agent_panel" }, "##agy_prompt_input");
        try std.testing.expectEqual(actual_wid, path_wid);
    }
    {
        var box_edges = uic.box(.{
            .h = .pixels(160),
            .border_edges = .bottom_only,
        });
        defer box_edges.end();
        _ = uic.chip("Fast##mode_chip", .{ .active = true, .min_w = 48.0, .max_w = 120.0 });
        _ = uic.btn("Auto Fit##fit_btn", .{ .w = Size.fitContent(60.0, 140.0) });
        _ = uic.menuItem("Planning##mode_item", true);
        _ = uic.circularActionButton("##send_btn", false, true);
        uic.banner("Test error banner", .err);
        _ = uic.markdownBubble("Hello `inline code` in bubble!", .{});
    }
    uic.endPass();

    // Frame 9: Verify clipCanvasToDamage inside a scrollPanel never erases middle items when hover jumps across rows
    const buildTreeFn = struct {
        fn build(ctx: *Context) void {
            var sp = ctx.scrollPanel("test_tree_scroll", .{
                .w = .pixels(200),
                .h = .pixels(200),
                .bg_color = Color.rgb(18, 23, 33),
                .padding = Padding.all(0),
                .gap = 0,
            });
            defer sp.end();
            for (0..5) |i| {
                var id_g = ctx.scopedId(i);
                defer id_g.end();
                _ = ctx.btn("Item", .{ .h = 24.0 });
            }
        }
    }.build;

    // Initial full paint with mouse hovering item 0 (y = 12)
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 50, 12, false, false, false);
    buildTreeFn(&uic);
    uic.endPass();
    uic.invalidateWindow();
    uic.clip_damage = Rect.xywh(0, 0, 320, 240);
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 50, 12, false, false, false);
    buildTreeFn(&uic);
    uic.endPass();

    // Middle item 2 is at y = 48..72; verify its neutral charcoal button fill color (uic.theme.control_bg) is painted at (50, 60)
    const item2_before = try surface.peekPixelColor(50, 60);
    try std.testing.expectEqual(uic.theme.control_bg, item2_before);

    // Jump mouse hover directly from item 0 (y = 12) to item 4 (y = 108), creating 2 disjoint damage rects
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 50, 108, false, false, false);
    buildTreeFn(&uic);
    uic.endPass();
    try std.testing.expectEqual(@as(usize, 2), uic.damage_list.len);

    // Paint with clipCanvasToDamage: scrollPanel background fill must NOT overwrite item 2 at (50, 60)
    {
        const save_cnt = surface.canvas().save();
        defer surface.canvas().restoreToCount(save_cnt);
        uic.clipCanvasToDamage(uic.dirty_rect.?);
        uic.clip_damage = uic.dirty_rect;
        uic.beginPass(.paint, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 50, 108, false, false, false);
        buildTreeFn(&uic);
        uic.endPass();
    }
    const item2_after = try surface.peekPixelColor(50, 60);
    try std.testing.expectEqual(uic.theme.control_bg, item2_after);
}

test "ui.Context: textFieldEx and textArea hotkeys (Cmd+A, word jump, mid-string edit, undo) and multi-click selection" {
    const surface = try skia.Surface.initRasterN32Premul(320, 240);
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

    var tf_buf: [128]u8 = undefined;
    var tf_len: usize = 11;
    @memcpy(tf_buf[0..11], "hello world");

    // 1. Focus textFieldEx and press Alt+Left (move caret before "world"), then insert "big "
    uic.focused_id = uic.resolveIdAndLabel("##tf").wid;
    const alt_left = [_]platform.KeyEvent{.{ .key = .left, .alt = true }};
    uic.key_events = &alt_left;
    uic.text_input = "big ";
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 0, 0, false, false, false);
    const res1 = uic.textFieldEx("##tf", &tf_buf, &tf_len, "", .{ .w = .pixels(260), .h = 28 });
    uic.endPass();
    try std.testing.expect(res1.changed);
    try std.testing.expectEqualStrings("hello big world", tf_buf[0..tf_len]);

    // 2. Double-click on first word ("hello") at x = 15, y = 14 -> selects "hello" (0..5)
    uic.key_events = &.{};
    uic.text_input = "";
    uic.mouse_click_count = 2;
    uic.mouse_shift = false;
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 15, 14, true, true, false);
    _ = uic.textFieldEx("##tf", &tf_buf, &tf_len, "", .{ .w = .pixels(260), .h = 28 });
    uic.endPass();
    try std.testing.expectEqual(@as(u32, 0), uic.fallback_text_input_state.anchor);
    try std.testing.expectEqual(@as(u32, 5), uic.fallback_text_input_state.cursor);

    // 3. Triple-click at x = 15, y = 14 -> selects entire text field (0..15)
    uic.mouse_click_count = 3;
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 15, 14, true, true, false);
    _ = uic.textFieldEx("##tf", &tf_buf, &tf_len, "", .{ .w = .pixels(260), .h = 28 });
    uic.endPass();
    try std.testing.expectEqual(@as(u32, 0), uic.fallback_text_input_state.anchor);
    try std.testing.expectEqual(@as(u32, 15), uic.fallback_text_input_state.cursor);

    // 4. Cmd+A then type "replaced" -> replaces all text, then Cmd+Z undoes back to "hello big world"
    uic.mouse_click_count = 1;
    const cmd_a = [_]platform.KeyEvent{.{ .key = .key_a, .cmd = true }};
    uic.key_events = &cmd_a;
    uic.text_input = "replaced";
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 0, 0, false, false, false);
    _ = uic.textFieldEx("##tf", &tf_buf, &tf_len, "", .{ .w = .pixels(260), .h = 28 });
    uic.endPass();
    try std.testing.expectEqualStrings("replaced", tf_buf[0..tf_len]);

    const cmd_z = [_]platform.KeyEvent{.{ .key = .key_z, .cmd = true }};
    uic.key_events = &cmd_z;
    uic.text_input = "";
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 0, 0, false, false, false);
    _ = uic.textFieldEx("##tf", &tf_buf, &tf_len, "", .{ .w = .pixels(260), .h = 28 });
    uic.endPass();
    try std.testing.expectEqualStrings("hello big world", tf_buf[0..tf_len]);

    // 5. Test textArea multi-line Up arrow + mid-line edit + triple-click line selection
    uic.fallback_text_input_state = .{};
    var ta_buf: [128]u8 = undefined;
    var ta_len: usize = 11;
    @memcpy(ta_buf[0..11], "first\nsecond"[0..11]);
    ta_len = 12;
    @memcpy(ta_buf[0..12], "first\nsecond");

    uic.focused_id = uic.resolveIdAndLabel("##ta").wid;
    const up_and_end = [_]platform.KeyEvent{
        .{ .key = .up },
        .{ .key = .right, .cmd = true },
    };
    uic.key_events = &up_and_end;
    uic.text_input = "!";
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 0, 0, false, false, false);
    _ = uic.textArea("##ta", &ta_buf, &ta_len, "", .pixels(260), 80.0);
    uic.endPass();
    try std.testing.expectEqualStrings("first!\nsecond", ta_buf[0..ta_len]);

    // Paint pass with selection active in textArea
    uic.key_events = &cmd_a;
    uic.text_input = "";
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 0, 0, false, false, false);
    _ = uic.textArea("##ta", &ta_buf, &ta_len, "", .pixels(260), 80.0);
    uic.endPass();
    uic.invalidateWindow();
    uic.clip_damage = Rect.xywh(0, 0, 320, 240);
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 0, 0, false, false, false);
    _ = uic.textArea("##ta", &ta_buf, &ta_len, "", .pixels(260), 80.0);
    uic.endPass();
    try std.testing.expectEqual(@as(u32, 0), uic.fallback_text_input_state.anchor);
    try std.testing.expectEqual(@as(u32, 13), uic.fallback_text_input_state.cursor);

    // 6. Test textFieldEx with inline prefix, Ctrl+E/K/W/U editing, same-frame external update, and 2-phase layout determinism
    uic.fallback_text_input_state = .{};
    var pfx_buf: [64]u8 = undefined;
    var pfx_len: usize = 11;
    @memcpy(pfx_buf[0..11], "bt full arg");

    // Click inside the prefix region (x = 4, y = 14) -> focuses input and snaps cursor to start of text
    uic.focused_id = 0;
    uic.mouse_click_count = 1;
    uic.key_events = &.{};
    uic.text_input = "";
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 4, 14, true, true, false);
    const pfx_focus_res = uic.textFieldEx("##pfx_tf", &pfx_buf, &pfx_len, "cmd...", .{ .w = .pixels(260), .h = 28, .prefix = ">" });
    uic.endPass();
    try std.testing.expect(pfx_focus_res.focused);
    try std.testing.expectEqual(@as(u32, 0), uic.fallback_text_input_state.cursor);

    // Ctrl+E moves to end, Ctrl+W deletes trailing word "arg" -> "bt full "
    const ctrl_ew = [_]platform.KeyEvent{
        .{ .key = .key_e, .ctrl = true },
        .{ .key = .key_w, .ctrl = true },
    };
    uic.key_events = &ctrl_ew;
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 0, 0, false, false, false);
    const ew_res = uic.textFieldEx("##pfx_tf", &pfx_buf, &pfx_len, "cmd...", .{ .w = .pixels(260), .h = 28, .prefix = ">" });
    uic.endPass();
    try std.testing.expect(ew_res.changed);
    try std.testing.expectEqualStrings("bt full ", pfx_buf[0..pfx_len]);

    // Move left 5 chars (cursor = 3, before "full "), Ctrl+K kills to end -> "bt "
    const left_and_k = [_]platform.KeyEvent{
        .{ .key = .left },
        .{ .key = .left },
        .{ .key = .left },
        .{ .key = .left },
        .{ .key = .left },
        .{ .key = .key_k, .ctrl = true },
    };
    uic.key_events = &left_and_k;
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 0, 0, false, false, false);
    _ = uic.textFieldEx("##pfx_tf", &pfx_buf, &pfx_len, "cmd...", .{ .w = .pixels(260), .h = 28, .prefix = ">" });
    uic.endPass();
    try std.testing.expectEqualStrings("bt ", pfx_buf[0..pfx_len]);

    // Ctrl+U clears from cursor to line start -> ""
    const ctrl_u = [_]platform.KeyEvent{.{ .key = .key_u, .ctrl = true }};
    uic.key_events = &ctrl_u;
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 0, 0, false, false, false);
    _ = uic.textFieldEx("##pfx_tf", &pfx_buf, &pfx_len, "cmd...", .{ .w = .pixels(260), .h = 28, .prefix = ">" });
    uic.endPass();
    try std.testing.expectEqual(@as(usize, 0), pfx_len);

    // Same-frame external replacement during input -> paint updates cursor in .paint + matches layout rect counts
    @memcpy(pfx_buf[0..4], "next");
    pfx_len = 4;
    uic.key_events = &.{};
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 0, 0, false, false, false);
    _ = uic.textFieldEx("##pfx_tf", &pfx_buf, &pfx_len, "cmd...", .{ .w = .pixels(260), .h = 28, .prefix = ">" });
    uic.endPass();
    uic.fallback_text_input_state.cursor = 1;
    uic.fallback_text_input_state.anchor = 1;
    @memcpy(pfx_buf[0..4], "step");
    uic.invalidateWindow();
    uic.clip_damage = Rect.xywh(0, 0, 320, 240);
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 0, 0, false, false, false);
    _ = uic.textFieldEx("##pfx_tf", &pfx_buf, &pfx_len, "cmd...", .{ .w = .pixels(260), .h = 28, .prefix = ">" });
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
    try std.testing.expectEqual(@as(u32, 4), uic.fallback_text_input_state.cursor);
    try std.testing.expectEqual(@as(u32, 4), uic.fallback_text_input_state.anchor);
    _ = app_runner_mod;
}

test "ui.Context: right-click contextMenu and built-in textFieldEx right-click menu 2-phase layout determinism" {
    const surface = try skia.Surface.initRasterN32Premul(400, 300);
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

    var menu_state = ContextMenuState{};
    var selected_item: ?usize = null;
    const menu_items = [_]ContextMenuItem{
        .{ .label = "Cut", .shortcut = "Cmd+X", .enabled = true },
        .{ .label = "Copy", .shortcut = "Cmd+C", .enabled = true },
        .{ .separator = true },
        .{ .label = "Delete", .shortcut = "Backspace", .enabled = true, .danger = true },
    };

    const buildMenuScene = struct {
        fn build(c_ctx: *Context, st: *ContextMenuState, items: []const ContextMenuItem, out_sel: *?usize) void {
            const target_r = c_ctx.nextRect(200, 80);
            if (c_ctx.rightClicked(target_r)) {
                st.openAt(c_ctx.mouse_x, c_ctx.mouse_y, 1);
            }
            if (c_ctx.contextMenu("test_ctx_menu", st, 180.0, items)) |idx| {
                out_sel.* = idx;
            }
        }
    }.build;

    // 1. Frame 1: Right-click inside target_r at (60, 40) -> opens contextMenu, both passes consume identical rects
    uic.right_mouse_pressed = true;
    uic.right_mouse_down = true;
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 400, 300), 60, 40, false, false, false);
    buildMenuScene(&uic, &menu_state, &menu_items, &selected_item);
    uic.endPass();
    try std.testing.expect(menu_state.open);

    uic.clip_damage = uic.dirty_rect;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 400, 300), 60, 40, false, false, false);
    buildMenuScene(&uic, &menu_state, &menu_items, &selected_item);
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);

    // 2. Frame 2: Hover + click item 1 ("Copy" at y = 40 + 4 + 25 + 12 = 81) and release -> selects item 1 and closes menu deterministically
    uic.right_mouse_pressed = false;
    uic.right_mouse_down = false;
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 400, 300), 90, 81, false, false, true);
    buildMenuScene(&uic, &menu_state, &menu_items, &selected_item);
    uic.endPass();
    try std.testing.expect(!menu_state.open);
    try std.testing.expectEqual(@as(?usize, 1), selected_item);

    uic.clip_damage = uic.dirty_rect;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 400, 300), 90, 81, false, false, true);
    buildMenuScene(&uic, &menu_state, &menu_items, &selected_item);
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);

    // 3. Built-in textFieldEx right-click menu: right-click opens deferred menu and clicking "Select All" selects all text
    var tf_buf: [64]u8 = undefined;
    var tf_len: usize = 9;
    @memcpy(tf_buf[0..9], "zig-menu!");
    uic.fallback_text_input_state = .{};

    uic.right_mouse_pressed = true;
    uic.right_mouse_down = true;
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 400, 300), 30, 14, false, false, false);
    const tf_r1 = uic.textFieldEx("##tf_ctx", &tf_buf, &tf_len, "", .{ .w = .pixels(200), .h = 28 });
    uic.endPass();
    try std.testing.expect(tf_r1.right_clicked);
    try std.testing.expect(uic.fallback_text_input_state.ctx_menu_open);

    uic.clip_damage = uic.dirty_rect;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 400, 300), 30, 14, false, false, false);
    _ = uic.textFieldEx("##tf_ctx", &tf_buf, &tf_len, "", .{ .w = .pixels(200), .h = 28 });
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
}

test "ui.Context: touch long-press context menu Copy and Paste in textFieldEx and textAreaInline" {
    const surface = try skia.Surface.initRasterN32Premul(400, 300);
    defer surface.deinit();
    const paint = try skia.Paint.init();
    defer paint.deinit();
    const font = try Font.init(null, 13.0);
    defer font.deinit();

    const MockClip = struct {
        var buf: [256]u8 = @splat(0);
        var len: usize = 0;

        fn getClip(out_ptr: ?[*]u8, cap: usize) callconv(.c) usize {
            if (out_ptr) |dst| {
                const n = @min(len, cap);
                if (n > 0) @memcpy(dst[0..n], buf[0..n]);
            }
            return len;
        }

        fn setClip(ptr: [*]const u8, in_len: usize) callconv(.c) void {
            const n = @min(in_len, buf.len);
            if (n > 0) @memcpy(buf[0..n], ptr[0..n]);
            len = n;
        }
    };
    MockClip.len = 0;

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{
        .width = 400.0,
        .height = 300.0,
        .is_touch_mode = true,
        .host_get_clipboard = MockClip.getClip,
        .host_set_clipboard = MockClip.setClip,
    };
    pctx.bindHostStores(&store, &snap);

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
        .touch_mode = true,
    };
    defer uic.deinit();

    // 1. textFieldEx: touch-down inside an existing selection preserves selection across long-press & Copy
    var tf_buf: [64]u8 = undefined;
    var tf_len: usize = 11;
    @memcpy(tf_buf[0..11], "hello world");
    const tf_st = uic.getTextInputState("##tf_touch_clip");
    tf_st.* = .{
        .initialized = true,
        .last_len = 11,
        .anchor = 0,
        .cursor = 5,
    };

    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 400, 300), 20, 14, true, true, false);
    _ = uic.textFieldEx("##tf_touch_clip", &tf_buf, &tf_len, "", .{ .w = .pixels(220), .h = 28 });
    uic.endPass();
    try std.testing.expectEqual(@as(u32, 0), tf_st.anchor);
    try std.testing.expectEqual(@as(u32, 5), tf_st.cursor);

    // Long-press fires right_mouse_pressed -> opens context menu without collapsing selection
    pctx.right_mouse_pressed = true;
    pctx.right_mouse_down = true;
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 400, 300), 20, 14, false, false, false);
    const tf_open = uic.textFieldEx("##tf_touch_clip", &tf_buf, &tf_len, "", .{ .w = .pixels(220), .h = 28 });
    uic.endPass();
    try std.testing.expect(tf_open.right_clicked);
    try std.testing.expect(tf_st.ctx_menu_open);
    try std.testing.expectEqual(@as(u32, 0), tf_st.anchor);
    try std.testing.expectEqual(@as(u32, 5), tf_st.cursor);

    uic.clip_damage = uic.dirty_rect;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 400, 300), 20, 14, false, false, false);
    _ = uic.textFieldEx("##tf_touch_clip", &tf_buf, &tf_len, "", .{ .w = .pixels(220), .h = 28 });
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);

    // Tap "Copy" (menu at (20, 14), item 3 at y = 14 + 4 + 34 + 7 + 34 + 17 = 110)
    pctx.right_mouse_pressed = false;
    pctx.right_mouse_down = false;
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 400, 300), 60, 110, true, true, false);
    _ = uic.textFieldEx("##tf_touch_clip", &tf_buf, &tf_len, "", .{ .w = .pixels(220), .h = 28 });
    uic.endPass();
    try std.testing.expect(!uic.mouse_pressed);

    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 400, 300), 60, 110, false, false, true);
    _ = uic.textFieldEx("##tf_touch_clip", &tf_buf, &tf_len, "", .{ .w = .pixels(220), .h = 28 });
    uic.endPass();
    try std.testing.expect(!tf_st.ctx_menu_open);
    try std.testing.expect(!uic.mouse_released);
    try std.testing.expectEqualStrings("hello", MockClip.buf[0..MockClip.len]);

    // 2. textAreaInline: tapping "Paste" inserts clipboard text and consumes click without clicking underlying button
    var ta_str = platform.InlineString(128).init("abc");
    const ta_st = uic.getTextInputState("##ta_touch_clip");
    ta_st.* = .{
        .initialized = true,
        .last_len = 3,
        .anchor = 3,
        .cursor = 3,
    };
    MockClip.setClip("!paste", 6);
    var under_btn_clicks: usize = 0;

    const Scene = struct {
        fn build(ctx: *Context, ta: *platform.InlineString(128), clicks: *usize) TextFieldResult {
            var col = ctx.column(.{ .w = .pixels(240), .h = .pixels(220), .gap = 12 });
            defer col.end();
            const res = ctx.textAreaInlineEx("##ta_touch_clip", ta, "", .{ .w = .fill, .min_lines = 4, .max_lines = 4 });
            if (ctx.btn("Under##ta_under_btn", .{ .w = .pixels(160), .h = 70 })) {
                clicks.* += 1;
            }
            return res;
        }
    };

    pctx.right_mouse_pressed = true;
    pctx.right_mouse_down = true;
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 400, 300), 60, 14, false, false, false);
    const ta_open = Scene.build(&uic, &ta_str, &under_btn_clicks);
    uic.endPass();
    try std.testing.expect(ta_open.right_clicked);
    try std.testing.expect(ta_st.ctx_menu_open);

    uic.clip_damage = uic.dirty_rect;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 400, 300), 60, 14, false, false, false);
    _ = Scene.build(&uic, &ta_str, &under_btn_clicks);
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);

    // Tap "Paste" (item 4 at y = 14 + 4 + 34 + 7 + 34 + 34 + 17 = 144, overlapping Under##ta_under_btn)
    pctx.right_mouse_pressed = false;
    pctx.right_mouse_down = false;
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 400, 300), 80, 144, true, true, false);
    _ = Scene.build(&uic, &ta_str, &under_btn_clicks);
    uic.endPass();
    try std.testing.expect(!uic.mouse_pressed);

    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 400, 300), 80, 144, false, false, true);
    const ta_paste = Scene.build(&uic, &ta_str, &under_btn_clicks);
    uic.endPass();
    try std.testing.expect(ta_paste.changed);
    try std.testing.expectEqualStrings("abc!paste", ta_str.slice());
    try std.testing.expectEqual(@as(usize, 0), under_btn_clicks);
    try std.testing.expect(!ta_st.ctx_menu_open);

    uic.clip_damage = uic.dirty_rect;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 400, 300), 80, 144, false, false, true);
    _ = Scene.build(&uic, &ta_str, &under_btn_clicks);
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
}

test "ui.Context: computeVirtualRange 2-phase layout determinism and exact scroll height" {
    const surface = try skia.Surface.initRasterN32Premul(320, 240);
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

    // Scroll down to y = 260 inside a 120px viewport with 100 items of height 24px (gap = 2px -> step = 26px)
    uic.fallback_scroll_state = .{ .scroll_y = 260.0, .content_height = 2598.0 };
    const buildVirtualList = struct {
        fn build(ctx: *Context, out_range: *VirtualRange) void {
            var sp = ctx.scrollPanel("virt_list", .{
                .w = .pixels(200),
                .h = .pixels(120),
                .padding = Padding.all(0),
                .gap = 2.0,
            });
            defer sp.end();
            const vr = ctx.computeVirtualRange(100, 26.0, 2);
            out_range.* = vr;
            if (vr.top_spacer_h > 0) ctx.spacer(vr.top_spacer_h);
            for (vr.first..vr.end) |idx| {
                var id_g = ctx.scopedId(idx);
                defer id_g.end();
                _ = ctx.btn("Row", .{ .h = 24.0 });
            }
            if (vr.bottom_spacer_h > 0) ctx.spacer(vr.bottom_spacer_h);
        }
    }.build;

    var vr_input: VirtualRange = .{ .first = 0, .end = 0, .top_spacer_h = 0, .bottom_spacer_h = 0 };
    var vr_paint: VirtualRange = .{ .first = 0, .end = 0, .top_spacer_h = 0, .bottom_spacer_h = 0 };

    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 0, 0, false, false, false);
    buildVirtualList(&uic, &vr_input);
    uic.endPass();

    // Base first is 260 / 26 = 10; with overscan = 2 -> first = 8
    try std.testing.expectEqual(@as(usize, 8), vr_input.first);
    try std.testing.expect(vr_input.end > vr_input.first and vr_input.end < 25);
    try std.testing.expectApproxEqAbs(@as(f32, 8.0 * 26.0 - 2.0), vr_input.top_spacer_h, 0.01);
    // Total content height of 100 items of 24px with 99 gaps of 2px = 2400 + 198 = 2598px
    try std.testing.expectApproxEqAbs(@as(f32, 2598.0), uic.fallback_scroll_state.content_height, 0.1);

    uic.clip_damage = Rect.xywh(0, 0, 320, 240);
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 0, 0, false, false, false);
    buildVirtualList(&uic, &vr_paint);
    uic.endPass();

    try std.testing.expectEqual(vr_input.first, vr_paint.first);
    try std.testing.expectEqual(vr_input.end, vr_paint.end);
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
}

test "ui.Context: per-frame preview parser memoization (parsePdfCached)" {
    const surface = try skia.Surface.initRasterN32Premul(480, 320);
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

    const sample_pdf = "%PDF-1.4\n1 0 obj\n<< /Type /Page >>\nendobj\nBT (Hello Memoized PDF) Tj ET\n%%EOF";
    var pdf_state = PdfViewState{};

    // Input pass: parses and populates per-frame cache
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 480, 320), 0, 0, false, false, false);
    const pdf_in = uic.parsePdfCached(sample_pdf, "sample.pdf");
    _ = uic.pdfViewerSource("pdf_test", 400.0, 80.0, &pdf_state, .{ .raw_bytes = sample_pdf, .file_path = "sample.pdf" });
    uic.endPass();

    // Paint pass (same frame, arena not reset): returns identical cached struct pointers without re-parsing
    uic.clip_damage = Rect.xywh(0, 0, 480, 320);
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 480, 320), 0, 0, false, false, false);
    const pdf_paint = uic.parsePdfCached(sample_pdf, "sample.pdf");
    _ = uic.pdfViewerSource("pdf_test", 400.0, 80.0, &pdf_state, .{ .raw_bytes = sample_pdf, .file_path = "sample.pdf" });
    uic.endPass();

    try std.testing.expectEqual(pdf_in, pdf_paint);
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
}

test "ui.Context: floating dropdown overlay does not shift underlying widgets and blocks click-through" {
    const surface = try skia.Surface.initRasterN32Premul(240, 320);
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

    const Helper = struct {
        fn build(
            c_ui: *Context,
            open: bool,
            sibling_top_out: *f32,
            under_clicked_out: *bool,
            overlay_clicked_out: *bool,
        ) void {
            _ = c_ui.dropdownSelect("##cfg_dd", "Debug Target", 200.0, 24.0, open);
            if (open) {
                _ = c_ui.reserveDropdownOverlay(68.0);
            }
            sibling_top_out.* = c_ui.nextCursorY();
            under_clicked_out.* = c_ui.listItem(.{ .label = "Underlying Row##under" });
            if (open) {
                _ = c_ui.beginDropdownOverlay();
                defer c_ui.endDropdownOverlay();
                overlay_clicked_out.* = c_ui.listItem(.{ .label = "Overlay Option##ov_opt", .meta = "lldb", .selected = true });
            }
        }
    };

    var y_closed: f32 = 0;
    var y_open: f32 = 0;
    var under_clicked = false;
    var overlay_clicked = false;

    // 1. Closed dropdown pass
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 240, 320), 60, 42, false, false, false);
    Helper.build(&uic, false, &y_closed, &under_clicked, &overlay_clicked);
    uic.endPass();

    // 2. Open dropdown pass: press & release at (60, 42), which overlaps both Underlying Row and Overlay Option
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 240, 320), 60, 42, true, true, false);
    Helper.build(&uic, true, &y_open, &under_clicked, &overlay_clicked);
    uic.endPass();

    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 240, 320), 60, 42, false, false, true);
    Helper.build(&uic, true, &y_open, &under_clicked, &overlay_clicked);
    uic.endPass();

    uic.clip_damage = Rect.xywh(0, 0, 240, 320);
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 240, 320), 60, 42, false, false, false);
    var dummy_under = false;
    var dummy_ov = false;
    Helper.build(&uic, true, &y_open, &dummy_under, &dummy_ov);
    uic.endPass();

    // Opening the dropdown must not shift the underlying row vertically
    try std.testing.expectApproxEqAbs(y_closed, y_open, 0.01);
    // Clicking inside the open dropdown must trigger the overlay option, not the underlying row
    try std.testing.expect(!under_clicked);
    try std.testing.expect(overlay_clicked);
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
}

test "ui.Context: focusAndSelectAll and focusScopedAndSelectAll highlight all text in textFieldEx across 2-phase frames" {
    const surface = try skia.Surface.initRasterN32Premul(320, 120);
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

    var find_buf: [64]u8 = undefined;
    var find_len: usize = 11;
    @memcpy(find_buf[0..11], "search_term");
    uic.fallback_text_input_state = .{ .cursor = 3, .anchor = 3, .last_len = 11, .initialized = true };

    // 1. Trigger focusScopedAndSelectAll (simulating Cmd+F focusing the Find Bar input)
    uic.focusScopedAndSelectAll(&.{"editor_pane"}, "##find_bar_input");

    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 120), 0, 0, false, false, false);
    {
        var sc = uic.scopedId("editor_pane");
        defer sc.end();
        const tf = uic.textFieldEx("##find_bar_input", &find_buf, &find_len, "Find...", .{ .w = .pixels(220), .h = 28 });
        try std.testing.expect(tf.focused);
    }
    uic.endPass();

    try std.testing.expectEqual(@as(u32, 0), uic.fallback_text_input_state.anchor);
    try std.testing.expectEqual(@as(u32, 11), uic.fallback_text_input_state.cursor);
    try std.testing.expect(uic.fallback_text_input_state.hasSelection());

    uic.clip_damage = Rect.xywh(0, 0, 320, 120);
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 120), 0, 0, false, false, false);
    {
        var sc = uic.scopedId("editor_pane");
        defer sc.end();
        _ = uic.textFieldEx("##find_bar_input", &find_buf, &find_len, "Find...", .{ .w = .pixels(220), .h = 28 });
    }
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);

    // 2. Typing immediately replaces the entire highlighted search query
    uic.text_input = "new";
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 120), 0, 0, false, false, false);
    {
        var sc = uic.scopedId("editor_pane");
        defer sc.end();
        const tf = uic.textFieldEx("##find_bar_input", &find_buf, &find_len, "Find...", .{ .w = .pixels(220), .h = 28 });
        try std.testing.expect(tf.changed);
    }
    uic.endPass();
    try std.testing.expectEqualStrings("new", find_buf[0..find_len]);
}

test "ui.Context: textAreaInlineEx word-wrapping, vertical auto-expansion, Shift+Enter newline, and Enter submit" {
    const surface = try skia.Surface.initRasterN32Premul(320, 240);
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

    var prompt = platform.InlineString(512){};
    const opts = TextAreaOptions{
        .w = .pixels(140.0),
        .min_lines = 1,
        .max_lines = 6,
        .line_h = 19.0,
        .pad_x = 4.0,
        .pad_y = 4.5,
        .borderless = true,
        .use_body_font = true,
        .submit_on_enter = true,
    };

    // 1. Empty prompt: 1 line height (19.0 + 9.0 = 28.0)
    const h_empty = uic.measureTextAreaHeight(prompt.slice(), 140.0, opts);
    try std.testing.expectApproxEqAbs(@as(f32, 28.0), h_empty, 0.01);

    // 2. Multi-word text that wraps across multiple lines grows height automatically
    prompt.set("This is a long sentence that wraps by word across multiple visual lines in the composer");
    const h_wrapped = uic.measureTextAreaHeight(prompt.slice(), 140.0, opts);
    try std.testing.expect(h_wrapped >= 28.0 + 19.0 * 2.0);

    // 3. Shift+Enter inserts a newline and grows height further; Enter submits without inserting a newline
    uic.focused_id = id("##test_expanding_prompt");
    const shift_enter = [_]platform.KeyEvent{.{ .key = .enter, .shift = true }};
    uic.key_events = &shift_enter;

    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 0, 0, false, false, false);
    const res_nl = uic.textAreaInlineEx("##test_expanding_prompt", &prompt, "Ask anything...", opts);
    const y_after_input = uic.nextCursorY();
    uic.endPass();

    try std.testing.expect(res_nl.changed);
    try std.testing.expect(!res_nl.submitted);
    try std.testing.expect(std.mem.endsWith(u8, prompt.slice(), "\n"));

    uic.clip_damage = Rect.xywh(0, 0, 320, 240);
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 0, 0, false, false, false);
    _ = uic.textAreaInlineEx("##test_expanding_prompt", &prompt, "Ask anything...", opts);
    const y_after_paint = uic.nextCursorY();
    uic.endPass();

    try std.testing.expectApproxEqAbs(y_after_input, y_after_paint, 0.01);
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);

    // Plain Enter submits
    const plain_enter = [_]platform.KeyEvent{.{ .key = .enter }};
    uic.key_events = &plain_enter;
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 0, 0, false, false, false);
    const res_sub = uic.textAreaInlineEx("##test_expanding_prompt", &prompt, "Ask anything...", opts);
    uic.endPass();
    try std.testing.expect(res_sub.submitted);
}

test "ui.Context: latch and useFrameCache preserve two-phase determinism across Pass.input and Pass.paint" {
    const surface = try skia.Surface.initRasterN32Premul(320, 240);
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

    const ComputedStats = struct {
        total: usize,
        calls: usize,
    };
    const ComputeCtx = struct {
        base: usize,
        call_counter: *usize,
        fn build(_: std.mem.Allocator, cctx: @This()) ComputedStats {
            cctx.call_counter.* += 1;
            return .{
                .total = cctx.base * 10,
                .calls = cctx.call_counter.*,
            };
        }
    };

    var show_panel: bool = true;
    var active_tab: u8 = 2;
    var compute_calls: usize = 0;

    // Pass.input: latch values BEFORE mid-frame mutation, and compute cached stats once
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 0, 0, false, false, false);
    const latched_show_in = uic.latch(bool, show_panel);
    const latched_tab_in = uic.latch(u8, active_tab);
    if (latched_show_in) {
        uic.label("Panel Visible", null);
    }
    const stats_in_1 = uic.useFrameCache(ComputedStats, "test_stats", ComputeCtx{
        .base = 7,
        .call_counter = &compute_calls,
    }, ComputeCtx.build);
    const stats_in_2 = uic.useFrameCache(ComputedStats, "test_stats", ComputeCtx{
        .base = 7,
        .call_counter = &compute_calls,
    }, ComputeCtx.build);
    // Simulate mid-frame state mutation during Pass.input
    show_panel = false;
    active_tab = 5;
    uic.endPass();

    try std.testing.expectEqual(true, latched_show_in);
    try std.testing.expectEqual(@as(u8, 2), latched_tab_in);
    try std.testing.expectEqual(@as(usize, 1), compute_calls);
    try std.testing.expectEqual(stats_in_1, stats_in_2);
    try std.testing.expectEqual(@as(usize, 70), stats_in_1.total);

    // Pass.paint: latch replays exact Pass.input values despite mid-frame mutation, and useFrameCache hits without recomputing
    uic.clip_damage = Rect.xywh(0, 0, 320, 240);
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 0, 0, false, false, false);
    const latched_show_paint = uic.latch(bool, show_panel);
    const latched_tab_paint = uic.latch(u8, active_tab);
    if (latched_show_paint) {
        uic.label("Panel Visible", null);
    }
    const stats_paint = uic.useFrameCache(ComputedStats, "test_stats", ComputeCtx{
        .base = 99,
        .call_counter = &compute_calls,
    }, ComputeCtx.build);
    uic.endPass();

    try std.testing.expectEqual(true, latched_show_paint);
    try std.testing.expectEqual(@as(u8, 2), latched_tab_paint);
    try std.testing.expectEqual(@as(usize, 1), compute_calls);
    try std.testing.expectEqual(stats_in_1, stats_paint);
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);

    // Verify 4-slot parsePdfCached does not thrash when 2 panes show different sources
    const pdf_a = "%PDF-1.4\n1 0 obj\n<< /Type /Page >>\nendobj\nBT (Doc A) Tj ET\n%%EOF";
    const pdf_b = "%PDF-1.4\n1 0 obj\n<< /Type /Page >>\nendobj\nBT (Doc B) Tj ET\n%%EOF";

    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 0, 0, false, false, false);
    const pa_in = uic.parsePdfCached(pdf_a, "a.pdf");
    const pb_in = uic.parsePdfCached(pdf_b, "b.pdf");
    uic.endPass();

    uic.beginPass(.paint, arena.allocator(), surface.canvas(), Rect.xywh(0, 0, 320, 240), 0, 0, false, false, false);
    const pa_paint = uic.parsePdfCached(pdf_a, "a.pdf");
    const pb_paint = uic.parsePdfCached(pdf_b, "b.pdf");
    uic.endPass();

    try std.testing.expect(pa_in != pb_in);
    try std.testing.expectEqual(pa_in, pa_paint);
    try std.testing.expectEqual(pb_in, pb_paint);
}

test "Context: audioPlayer and videoPlayer two-phase execution" {
    const surface = try skia.Surface.initRasterN32Premul(640, 360);
    defer surface.deinit();

    const font = try Font.init(null, 12.0);
    defer font.deinit();

    const paint = try skia.Paint.init();
    defer paint.deinit();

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

    var audio_st = AudioPlayerState{};
    var video_st = VideoPlayerState{};
    const win_r = Rect.xywh(0, 0, 640, 360);

    // Pass.input
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 320.0, 180.0, false, false, false);
    const aud_res1 = uic.audioPlayer("test_aud", 640.0, 180.0, &audio_st, .{});
    const vid_res1 = uic.videoPlayer("test_vid", 640.0, 180.0, &video_st, .{});
    uic.endPass();

    try std.testing.expect(aud_res1.duration > 0.0);
    try std.testing.expect(vid_res1.duration > 0.0);

    // Pass.paint
    uic.clip_damage = win_r;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, 320.0, 180.0, false, false, false);
    const aud_res2 = uic.audioPlayer("test_aud", 640.0, 180.0, &audio_st, .{});
    const vid_res2 = uic.videoPlayer("test_vid", 640.0, 180.0, &video_st, .{});
    uic.endPass();

    try std.testing.expectEqual(aud_res1.duration, aud_res2.duration);
    try std.testing.expectEqual(vid_res1.duration, vid_res2.duration);
}

test "ui.Context: touch mode hit targets, panning click suppression, 34pt context menu, and 2-phase determinism" {
    const surface = try skia.Surface.initRasterN32Premul(400, 320);
    defer surface.deinit();
    const paint = try Paint.init();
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

    // 1. Desktop vs Touch contextMenuItemHeight (25pt vs 34pt)
    try std.testing.expectEqual(@as(f32, 25.0), uic.contextMenuItemHeight());
    uic.touch_mode = true;
    try std.testing.expectEqual(@as(f32, 34.0), uic.contextMenuItemHeight());

    // 2. trackInteraction click suppression while touch_panning == true
    const win_r = Rect.xywh(0, 0, 400, 320);
    uic.touch_panning = false;
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 40, 18, true, true, false);
    const press_clicked = uic.btn("PanTest##btn", .{ .w = .pixels(120), .h = 36 });
    uic.endPass();
    try std.testing.expect(!press_clicked);

    uic.touch_panning = true;
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 40, 18, false, false, true);
    const pan_release_clicked = uic.btn("PanTest##btn", .{ .w = .pixels(120), .h = 36 });
    uic.endPass();
    try std.testing.expect(!pan_release_clicked);

    // Clean non-panning tap triggers button click
    uic.touch_panning = false;
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 40, 18, true, true, false);
    _ = uic.btn("PanTest##btn", .{ .w = .pixels(120), .h = 36 });
    uic.endPass();
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 40, 18, false, false, true);
    const tap_clicked = uic.btn("PanTest##btn", .{ .w = .pixels(120), .h = 36 });
    uic.endPass();
    try std.testing.expect(tap_clicked);

    // 3. Expanded splitterSash touch grab zone (12pt padding catches 9pt offset in touch mode)
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 9, 80, true, true, false);
    const sash_touch = uic.splitterSash("##touch_sash", true, 200.0);
    uic.endPass();
    try std.testing.expect(sash_touch.dragging);

    uic.touch_mode = false;
    uic.active_id = 0;
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 9, 80, true, true, false);
    const sash_desktop = uic.splitterSash("##desktop_sash", true, 200.0);
    uic.endPass();
    try std.testing.expect(!sash_desktop.dragging);

    // 4. Touch mode contextMenu 2-phase Pass.input -> Pass.paint rect determinism (34pt rows)
    uic.touch_mode = true;
    var menu_st = ContextMenuState{};
    menu_st.openAt(20, 20, 1);
    const items = [_]ContextMenuItem{
        .{ .label = "Copy", .shortcut = "Cmd+C" },
        .{ .separator = true },
        .{ .label = "Paste", .shortcut = "Cmd+V" },
    };
    const menu_r = uic.contextMenuRect(20, 20, 180, &items);
    // 8pt padding + 2*34pt items + 7pt separator = 83pt height
    try std.testing.expectEqual(@as(f32, 83.0), menu_r.bottom - menu_r.top);

    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 0, 0, false, false, false);
    _ = uic.contextMenu("touch_ctx_menu", &menu_st, 180.0, &items);
    uic.endPass();

    uic.clip_damage = win_r;
    uic.invalidateWindow();
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, 0, 0, false, false, false);
    _ = uic.contextMenu("touch_ctx_menu", &menu_st, 180.0, &items);
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
}

test "ui.Context: windowId and createNewWindow two-phase Pass.input -> Pass.paint determinism" {
    const surface = try skia.Surface.initRasterN32Premul(320, 120);
    defer surface.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();

    var pctx = platform.PlatformContext{ .window_id = 7, .width = 320, .height = 120 };
    pctx.bindHostStores(&store, &snap);

    const font_mgr = try skia.FontMgr.initDefault();
    defer font_mgr.deinit();
    const tf = try font_mgr.matchFamilyStyle(null, 400, 5, .upright);
    defer if (tf) |t| t.deinit();
    const font = try skia.Font.init(tf, 13.0);
    defer font.deinit();
    const paint = try skia.Paint.init();
    defer paint.deinit();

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

    try std.testing.expectEqual(@as(u32, 7), uic.windowId());

    platform.enableTestNewWindowCapture(true);
    defer platform.enableTestNewWindowCapture(false);

    const win_r = Rect.xywh(0, 0, 320, 120);
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 40, 18, true, true, false);
    if (uic.btn("New Window##nw_test_btn", .{ .w = .pixels(120), .h = 32 })) {
        _ = uic.createNewWindow("/tmp/ws_from_ui_btn");
    }
    uic.endPass();

    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 40, 18, false, false, true);
    if (uic.btn("New Window##nw_test_btn", .{ .w = .pixels(120), .h = 32 })) {
        _ = uic.createNewWindow("/tmp/ws_from_ui_btn");
    }
    uic.endPass();

    try std.testing.expectEqual(@as(usize, 1), platform.getTestNewWindowCount());
    try std.testing.expectEqualStrings("/tmp/ws_from_ui_btn", platform.getLastTestNewWindowWorkspace());

    _ = arena.reset(.retain_capacity);
    uic.clip_damage = win_r;
    uic.invalidateWindow();
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, 40, 18, false, false, false);
    if (uic.btn("New Window##nw_test_btn", .{ .w = .pixels(120), .h = 32 })) {
        _ = uic.createNewWindow("/tmp/ws_from_ui_btn");
    }
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
}

test "ui.Context: btn neutral charcoal variants, documentTabEx charcoal, and listItemEx left-elided meta 2-phase determinism" {
    const surface = try skia.Surface.initRasterN32Premul(280, 260);
    defer surface.deinit();
    const paint = try Paint.init();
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

    const Scene = struct {
        fn build(ctx: *Context) void {
            _ = ctx.btn("Cancel##charcoal", .{ .w = .pixels(100), .h = 28 });
            _ = ctx.btn("Save##primary", .{ .w = .pixels(100), .h = 28, .variant = .primary });
            _ = ctx.btn("Delete##danger", .{ .w = .pixels(100), .h = 28, .variant = .danger });
            _ = ctx.documentTabEx("main.zig##tab1", false, null, false);
            // Short label + long path meta in 280pt row -> >= 56pt remains, so meta left-elides with "…"
            _ = ctx.listItemEx(.{
                .label = "stdalign.h##m1",
                .meta = "vendor/llvm-project/clang/assets/zig/lib/include/stdalign.h",
                .meta_color = Color.rgb(255, 180, 90),
                .icon_text = "H",
                .height = 24.0,
            });
            // Long label in 280pt row -> balanced share guarantees >= 92pt for label while left-eliding meta instead of dropping it
            _ = ctx.listItemEx(.{
                .label = "very_long_component_filename_that_fills_nearly_all_width.zig##m2",
                .meta = "assets/zig/lib/include/stdalign.h",
                .meta_color = Color.rgb(255, 180, 90),
                .icon_text = "Z",
                .height = 24.0,
            });
            // Long label + tiny git meta "M" -> short meta stays visible
            _ = ctx.listItemEx(.{
                .label = "another_very_long_component_filename_with_git_badge.zig##m3",
                .meta = "M",
                .meta_color = Color.rgb(255, 180, 90),
                .icon_text = "Z",
                .height = 24.0,
            });
        }
    };

    const win_r = Rect.xywh(0, 0, 280, 260);
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, -100, -100, false, false, false);
    Scene.build(&uic);
    uic.endPass();

    surface.canvas().clear(Color.rgb(10, 10, 10));
    uic.clip_damage = win_r;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, -100, -100, false, false, false);
    Scene.build(&uic);
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);

    // 1. Verify btn fill colors (root container has gap=0):
    //    btn 0 (y=0..28) -> control_bg, btn 1 (y=28..56) -> accent, btn 2 (y=56..84) -> danger
    try std.testing.expectEqual(uic.theme.control_bg, try surface.peekPixelColor(90, 14));
    try std.testing.expectEqual(uic.theme.accent, try surface.peekPixelColor(90, 42));
    try std.testing.expectEqual(uic.theme.danger, try surface.peekPixelColor(90, 70));

    // 2. Verify documentTabEx inactive fill uses neutral charcoal bg_panel (y=84..118)
    try std.testing.expectEqual(uic.theme.bg_panel, try surface.peekPixelColor(80, 101));

    // 3. Verify listItemEx rows 1, 2, and 3 all preserve visible right-aligned meta
    //    (left-elided for long paths when max_meta_w >= 44pt, intact for short "M").
    //    `meta_color` is warm orange (R=255, B=90) while label text is neutral gray (R<=B), even with AA.
    var meta_row1_lit: usize = 0;
    var meta_row2_lit: usize = 0;
    var meta_row3_lit: usize = 0;
    var x: i32 = 240;
    while (x < 274) : (x += 1) {
        var y1: i32 = 122;
        while (y1 < 138) : (y1 += 1) {
            const c1 = try surface.peekPixelColor(x, y1);
            if (((c1 >> 16) & 0xFF) > (c1 & 0xFF) + 20) meta_row1_lit += 1;
        }
        var y2: i32 = 146;
        while (y2 < 162) : (y2 += 1) {
            const c2 = try surface.peekPixelColor(x, y2);
            if (((c2 >> 16) & 0xFF) > (c2 & 0xFF) + 20) meta_row2_lit += 1;
        }
        var y3: i32 = 170;
        while (y3 < 186) : (y3 += 1) {
            const c3 = try surface.peekPixelColor(x, y3);
            if (((c3 >> 16) & 0xFF) > (c3 & 0xFF) + 20) meta_row3_lit += 1;
        }
    }
    try std.testing.expect(meta_row1_lit > 0);
    try std.testing.expect(meta_row2_lit > 0);
    try std.testing.expect(meta_row3_lit > 0);

    // 4. Verify hover on btn 0 (y=14) paints control_hover and hover on documentTabEx (y=101) paints control_bg
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 90, 14, false, false, false);
    Scene.build(&uic);
    uic.endPass();
    surface.canvas().clear(Color.rgb(10, 10, 10));
    uic.clip_damage = win_r;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, 90, 14, false, false, false);
    Scene.build(&uic);
    uic.endPass();
    try std.testing.expectEqual(uic.theme.control_hover, try surface.peekPixelColor(90, 14));

    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 80, 101, false, false, false);
    Scene.build(&uic);
    uic.endPass();
    surface.canvas().clear(Color.rgb(10, 10, 10));
    uic.clip_damage = win_r;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, 80, 101, false, false, false);
    Scene.build(&uic);
    uic.endPass();
    try std.testing.expectEqual(uic.theme.control_bg, try surface.peekPixelColor(80, 101));
}

test "ui.Context: dropdownSelect and listItemEx elide long labels and balance meta across 2-phase frames" {
    const surface = try skia.Surface.initRasterN32Premul(240, 200);
    defer surface.deinit();
    const paint = try Paint.init();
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

    const Scene = struct {
        fn build(ctx: *Context, dd_clicked_out: *bool, svd_action_out: *bool) void {
            var root_col = ctx.column(.{ .w = .pixels(220.0), .padding = Padding.xy(8, 6), .gap = 4.0 });
            defer root_col.end();

            // 1. Long dropdown label in 168pt selector (avail_w=136pt): must elide cleanly before chevron
            dd_clicked_out.* = ctx.dropdownSelect("##dd_elide", "STM32F407VG (OpenOCD SWD)", 168.0, 24.0, false);

            // 2. Target-dropdown style row (long label + short badge)
            _ = ctx.listItemEx(.{
                .label = "Debug Editor (skia-window)##dd_row",
                .meta = "lldb",
                .meta_color = Color.rgb(255, 180, 90),
                .selected = true,
                .height = 24.0,
            });

            // 3. SVD indented register row (long label + 0x55000000 meta + action "R")
            const svd_res = ctx.listItemEx(.{
                .label = "MODER @ 0x40020C00##svd_moder",
                .meta = "0x55000000",
                .meta_color = Color.rgb(255, 180, 90),
                .icon_text = "▾",
                .action_label = "R",
                .indent_level = 1,
                .height = 24.0,
            });
            svd_action_out.* = svd_res.action_clicked;

            // 4. Call stack row (long function name + file:line meta)
            _ = ctx.listItemEx(.{
                .label = "#0 EditorState.openFile##fr_0",
                .meta = "state.zig:42",
                .meta_color = Color.rgb(255, 180, 90),
                .height = 24.0,
            });

            // 5. Ultra-narrow container (<44pt meta budget) drops oversized meta cleanly without crashing or crowding
            {
                var narrow_col = ctx.column(.{ .w = .pixels(110.0), .padding = Padding.all(0) });
                defer narrow_col.end();
                _ = ctx.listItemEx(.{
                    .label = "very_long_label_inside_narrow_col##narrow",
                    .meta = "very/long/meta/path/that_exceeds_44pt.zig",
                    .meta_color = Color.rgb(255, 180, 90),
                    .icon_text = "Z",
                    .height = 24.0,
                });
            }
        }
    };

    const win_r = Rect.xywh(0, 0, 240, 200);
    var dd_clicked = false;
    var svd_action_clicked = false;

    // Frame 1: Idle input + paint
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, -100, -100, false, false, false);
    Scene.build(&uic, &dd_clicked, &svd_action_clicked);
    uic.endPass();

    surface.canvas().clear(Color.rgb(18, 18, 20));
    uic.clip_damage = win_r;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, -100, -100, false, false, false);
    var dummy_dd = false;
    var dummy_act = false;
    Scene.build(&uic, &dummy_dd, &dummy_act);
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
    try std.testing.expect(!dd_clicked);
    try std.testing.expect(!svd_action_clicked);

    // Verify dropdown label elided strictly before chevron gap (r.left=8, r.right=176 -> avail_w=136pt; gap x=153..155 stays control_bg)
    const elided_dd = elideTextToWidth(&uic, font, "STM32F407VG (OpenOCD SWD)", 168.0 - 32.0);
    try std.testing.expect(std.mem.endsWith(u8, elided_dd, "…"));
    try std.testing.expect(uic.measureTextCached(font, elided_dd) <= 168.0 - 32.0);
    var gy: i32 = 10;
    while (gy < 26) : (gy += 1) {
        try std.testing.expectEqual(uic.theme.control_bg, try surface.peekPixelColor(154, gy));
    }

    // Verify all 3 220pt listItemEx rows painted orange meta on the right, and narrow row dropped oversized meta
    var dd_meta_lit: usize = 0;
    var svd_meta_lit: usize = 0;
    var stack_meta_lit: usize = 0;
    var narrow_meta_lit: usize = 0;
    var x: i32 = 135;
    while (x < 208) : (x += 1) {
        var y_dd: i32 = 34;
        while (y_dd < 58) : (y_dd += 1) {
            const px_dd = try surface.peekPixelColor(x, y_dd);
            if (((px_dd >> 16) & 0xFF) > (px_dd & 0xFF) + 20) dd_meta_lit += 1;
        }
        var y_svd: i32 = 62;
        while (y_svd < 86) : (y_svd += 1) {
            const px_svd = try surface.peekPixelColor(x, y_svd);
            if (((px_svd >> 16) & 0xFF) > (px_svd & 0xFF) + 20) svd_meta_lit += 1;
        }
        var y_st: i32 = 90;
        while (y_st < 114) : (y_st += 1) {
            const px_st = try surface.peekPixelColor(x, y_st);
            if (((px_st >> 16) & 0xFF) > (px_st & 0xFF) + 20) stack_meta_lit += 1;
        }
    }
    var nx: i32 = 75;
    while (nx < 112) : (nx += 1) {
        var y_nar: i32 = 118;
        while (y_nar < 142) : (y_nar += 1) {
            const px_nar = try surface.peekPixelColor(nx, y_nar);
            if (((px_nar >> 16) & 0xFF) > (px_nar & 0xFF) + 20) narrow_meta_lit += 1;
        }
    }
    try std.testing.expect(dd_meta_lit > 0);
    try std.testing.expect(svd_meta_lit > 0);
    try std.testing.expect(stack_meta_lit > 0);
    try std.testing.expectEqual(@as(usize, 0), narrow_meta_lit);

    // Frame 2: Click dropdownSelect (y=18) in 2-phase input -> paint
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 80, 18, true, true, false);
    Scene.build(&uic, &dd_clicked, &svd_action_clicked);
    uic.endPass();

    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 80, 18, false, false, true);
    Scene.build(&uic, &dd_clicked, &svd_action_clicked);
    uic.endPass();
    try std.testing.expect(dd_clicked);

    surface.canvas().clear(Color.rgb(18, 18, 20));
    uic.clip_damage = win_r;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, 80, 18, false, false, false);
    Scene.build(&uic, &dummy_dd, &dummy_act);
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
}

test "ringGauge and thinProgressBar render deterministically in 2-phase input and paint" {
    const surface = try skia.Surface.initRasterN32Premul(240, 120);
    defer surface.deinit();
    const paint = try Paint.init();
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

    const win_r = Rect.xywh(0, 0, 240, 120);
    const Scene = struct {
        fn build(c_ui: *Context) void {
            var r = c_ui.row(.{ .padding = Padding.all(8), .gap = 12 });
            defer r.end();
            c_ui.ringGauge("HEAP", "62%", 0.622, 1, 44.0);
            c_ui.thinProgressBar(0.425, 2, 72.0, 4.0);
        }
    };

    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 0, 0, false, false, false);
    Scene.build(&uic);
    uic.endPass();

    surface.canvas().clear(Color.rgb(18, 18, 20));
    uic.clip_damage = win_r;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, 0, 0, false, false, false);
    Scene.build(&uic);
    uic.endPass();

    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
}

test "ui.Context: treeFolderNodeEx requestNextFrame and scrolled scrollPanel shrink determinism" {
    const surface = try skia.Surface.initRasterN32Premul(320, 200);
    defer surface.deinit();
    const paint = try Paint.init();
    defer paint.deinit();
    const font = try Font.init(null, 13.0);
    defer font.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 320, .height = 200 };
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

    const win_r = Rect.xywh(0, 0, 320, 200);
    const State = struct {
        expanded: bool = false,
        item_count: usize = 30,
    };
    var st = State{};
    const Scene = struct {
        fn build(c_ui: *Context, s: *State) void {
            var sp = c_ui.scrollPanel("test_tree_scroll", .{ .h = .pixels(160) });
            defer sp.end();
            _ = c_ui.treeFolderNodeEx("src##dir_src", 0, &s.expanded, "");
            const vr = c_ui.computeVirtualRange(s.item_count, 22.0, 2);
            if (vr.top_spacer_h > 0) c_ui.spacer(vr.top_spacer_h);
            for (vr.first..vr.end) |idx| {
                var idg = c_ui.scopedId(idx);
                defer idg.end();
                _ = c_ui.listItem(.{ .label = "item", .height = 22.0 });
            }
            if (vr.bottom_spacer_h > 0) c_ui.spacer(vr.bottom_spacer_h);
        }
    };

    // Frame 1: initial layout establishes folder row at y in [0, 22]
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 0, 0, false, false, false);
    Scene.build(&uic, &st);
    uic.endPass();
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, 0, 0, false, false, false);
    Scene.build(&uic, &st);
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);

    // Frame 2: press + release click on `src` toggles expanded & requests next frame
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 40, 11, true, true, false);
    Scene.build(&uic, &st);
    uic.endPass();

    _ = arena.reset(.retain_capacity);
    pctx.needs_continuous_redraw = false;
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 40, 11, false, false, true);
    Scene.build(&uic, &st);
    uic.endPass();
    try std.testing.expect(st.expanded);
    try std.testing.expect(uic.animating_this_frame);
    try std.testing.expect(pctx.needs_continuous_redraw);
    try std.testing.expect(uic.dirty_rect != null);

    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, 40, 11, false, false, false);
    Scene.build(&uic, &st);
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);

    // Frame 3: scroll down, then shrink list (simulating collapse) -> Pass.input == Pass.paint
    const scroll_st = uic.useState(ScrollState, "test_tree_scroll", .{});
    scroll_st.scroll_y = 320.0;
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 0, 0, false, false, false);
    Scene.build(&uic, &st);
    uic.endPass();
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, 0, 0, false, false, false);
    Scene.build(&uic, &st);
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);

    // Shrink item_count while scroll_y = 320 -> endScrollBox clamps scroll_y to 0 cleanly
    st.item_count = 2;
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 0, 0, false, false, false);
    Scene.build(&uic, &st);
    uic.endPass();
    try std.testing.expectEqual(@as(f32, 0.0), scroll_st.scroll_y);
    try std.testing.expect(uic.animating_this_frame);

    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, 0, 0, false, false, false);
    Scene.build(&uic, &st);
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
}

test "ui.Context: trackVisualState marks only changed listItemEx rows dirty on data-driven selection change" {
    const surface = try skia.Surface.initRasterN32Premul(320, 160);
    defer surface.deinit();
    const paint = try Paint.init();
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

    const win_r = Rect.xywh(0, 0, 320, 160);
    const Scene = struct {
        fn build(c_ui: *Context, sel_idx: usize) void {
            var col = c_ui.column(.{ .padding = Padding.all(8), .gap = 4 });
            defer col.end();
            const names = [_][]const u8{ "alpha.zig", "beta.zig", "gamma.zig", "delta.zig" };
            for (names, 0..) |name, i| {
                var idg = c_ui.scopedId(i);
                defer idg.end();
                _ = c_ui.listItemEx(.{
                    .label = name,
                    .selected = (i == sel_idx),
                    .height = 22.0,
                });
            }
        }
    };

    // Frame 1: Initial build seeds visual state slots without spurious dirtying after endPass
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, -100, -100, false, false, false);
    Scene.build(&uic, 0);
    uic.endPass();
    uic.clip_damage = win_r;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, -100, -100, false, false, false);
    Scene.build(&uic, 0);
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);

    // Frame 2: Unchanged items -> 0% idle (dirty_rect == null)
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, -100, -100, false, false, false);
    Scene.build(&uic, 0);
    uic.endPass();
    try std.testing.expect(uic.dirty_rect == null);

    // Frame 3: Programmatic selection move 0 -> 2 marks only rows 0 and 2 dirty (2 damage rects)
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, -100, -100, false, false, false);
    Scene.build(&uic, 2);
    uic.endPass();
    try std.testing.expect(uic.dirty_rect != null);
    try std.testing.expectEqual(@as(usize, 2), uic.damage_list.len);
    uic.clip_damage = uic.dirty_rect;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, -100, -100, false, false, false);
    Scene.build(&uic, 2);
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);

    // Frame 4: Settled again -> dirty_rect == null
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, -100, -100, false, false, false);
    Scene.build(&uic, 2);
    uic.endPass();
    try std.testing.expect(uic.dirty_rect == null);
}

test "ui.Context: 2-phase CrashBreadcrumbs tracking across Pass.input and Pass.paint" {
    const surface = try skia.Surface.initRasterN32Premul(320, 160);
    defer surface.deinit();
    const paint = try Paint.init();
    defer paint.deinit();
    const font = try Font.init(null, 13.0);
    defer font.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 320.0, .height = 160.0 };
    pctx.bindHostStores(&store, &snap);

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

    const win_r = Rect.xywh(0, 0, 320, 160);
    const Scene = struct {
        fn build(c_ui: *Context, p_ctx: *platform.PlatformContext) !void {
            var s1 = c_ui.scopedState("root_panel");
            defer s1.end();
            var col = c_ui.column(.{ .padding = Padding.all(8), .gap = 4 });
            defer col.end();
            var s2 = c_ui.scopedState("toolbar");
            defer s2.end();
            try std.testing.expectEqualStrings("root_panel/toolbar", p_ctx.breadcrumbs.uiScope());
            _ = c_ui.btn("Action##bc_btn", .{ .w = .pixels(100), .h = 28 });
            try std.testing.expectEqualStrings("Action##bc_btn", p_ctx.breadcrumbs.uiLastWidget());
            try std.testing.expect(p_ctx.breadcrumbs.ui_top_widget_id != 0);
            try std.testing.expectEqual(@as(u8, 2), p_ctx.breadcrumbs.ui_id_depth);
        }
    };

    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, -100, -100, false, false, false);
    try std.testing.expectEqual(@as(u8, 1), pctx.breadcrumbs.ui_pass);
    try Scene.build(&uic, &pctx);
    try std.testing.expect(pctx.breadcrumbs.ui_rect_count > 0);
    uic.endPass();
    try std.testing.expectEqual(@as(u8, 0), pctx.breadcrumbs.ui_pass);

    uic.clip_damage = win_r;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, -100, -100, false, false, false);
    try std.testing.expectEqual(@as(u8, 2), pctx.breadcrumbs.ui_pass);
    try Scene.build(&uic, &pctx);
    uic.endPass();
    try std.testing.expectEqual(@as(u8, 0), pctx.breadcrumbs.ui_pass);
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
    try std.testing.expectEqual(@as(u32, @truncate(uic.last_paint_rect_count)), pctx.breadcrumbs.ui_rect_count);
}

test {
    _ = @import("dual_backend_test.zig");
    _ = @import("text_editor.zig");
    _ = declarative_mod;
    _ = theme_mod;
}
