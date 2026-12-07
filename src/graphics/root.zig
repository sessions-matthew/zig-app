//! Pure-Zig graphics and UX abstraction module (`graphics -> skia -> platform -> ui -> zig_app`).
//! Provides Skia-compatible geometry/color types, cross-backend UX tokens, an abstract
//! 2D `Painter` vtable, and a retained `NativeWidgetBackend` contract.

const std = @import("std");

pub const geometry = @import("geometry.zig");
pub const color = @import("color.zig");
pub const ux = @import("ux.zig");
pub const painter_mod = @import("painter.zig");
pub const native_widget = @import("native_widget.zig");
pub const syntax = @import("syntax.zig");

pub const Point = geometry.Point;
pub const IPoint = geometry.IPoint;
pub const Size2D = geometry.Size2D;
pub const ISize = geometry.ISize;
pub const RectData = geometry.RectData;
pub const IRectData = geometry.IRectData;
pub const Rect = geometry.Rect;
pub const IRect = geometry.IRect;

pub const Color = color.Color;

pub const BackendMode = ux.BackendMode;
pub const AppearanceMode = ux.AppearanceMode;
pub const FontRole = ux.FontRole;
pub const FontSizes = ux.FontSizes;
pub const ThemePalette = ux.ThemePalette;
pub const ThemePreset = ux.ThemePreset;
pub const UxMetrics = ux.UxMetrics;

pub const Painter = painter_mod.Painter;
pub const NullPainter = painter_mod.NullPainter;

pub const NativeWidgetKind = native_widget.NativeWidgetKind;
pub const NativeButtonVariant = native_widget.NativeButtonVariant;
pub const NativeWidgetFlags = native_widget.NativeWidgetFlags;
pub const NativeWidgetDesc = native_widget.NativeWidgetDesc;
pub const NativeWidgetEventKind = native_widget.NativeWidgetEventKind;
pub const NativeWidgetSelection = native_widget.NativeWidgetSelection;
pub const NativeWidgetEvent = native_widget.NativeWidgetEvent;
pub const NativeWidgetBackend = native_widget.NativeWidgetBackend;
pub const SyntaxLanguage = syntax.SyntaxLanguage;
pub const TokenKind = syntax.TokenKind;
pub const TokenSpan = syntax.TokenSpan;
pub const SyntaxPalette = syntax.SyntaxPalette;
pub const SyntaxTokenizer = syntax.SyntaxTokenizer;
pub const AnsiStyleSpan = syntax.AnsiStyleSpan;
pub const adaptAnsiFgForTheme = syntax.adaptAnsiFgForTheme;

test {
    _ = syntax;
}

test "graphics geometry, color, UxMetrics, FontSizes, NullPainter, and NativeWidgetDesc digest" {
    const a = Rect.xywh(10, 20, 100, 40);
    const b = Rect.ltrb(50, 30, 150, 90);
    try std.testing.expect(Rect.intersects(a, b));
    const inter = Rect.intersect(a, b);
    try std.testing.expectEqual(@as(f32, 50), inter.left);
    try std.testing.expectEqual(@as(f32, 30), inter.top);
    try std.testing.expectEqual(@as(f32, 110), inter.right);
    try std.testing.expectEqual(@as(f32, 60), inter.bottom);
    try std.testing.expectApproxEqAbs(@as(f32, 1800), Rect.area(inter), 0.01);
    try std.testing.expect(Rect.contains(a, 25, 35));
    try std.testing.expect(!Rect.contains(a, 5, 35));

    const c = Color.argb(0xAA, 0x11, 0x22, 0x33);
    try std.testing.expectEqual(@as(u8, 0xAA), Color.getA(c));
    try std.testing.expectEqual(@as(u8, 0x11), Color.getR(c));
    try std.testing.expectEqual(@as(u8, 0x22), Color.getG(c));
    try std.testing.expectEqual(@as(u8, 0x33), Color.getB(c));

    try std.testing.expectEqual(@as(?BackendMode, .skia), BackendMode.parse("skia"));
    try std.testing.expectEqual(@as(?BackendMode, .native), BackendMode.parse("native"));
    try std.testing.expectEqual(@as(?BackendMode, .hybrid), BackendMode.parse("hybrid"));
    try std.testing.expectEqual(@as(?BackendMode, null), BackendMode.parse("invalid"));

    var null_p = NullPainter{};
    const p = null_p.painter();
    const s0 = p.save();
    p.clipRect(a);
    p.fillRect(a, ThemePalette.dark.accent, 6.0);
    p.drawText(.body, "Hello", 12, 24, ThemePalette.dark.text_primary);
    p.restoreToCount(s0);
    try std.testing.expect(p.measureText(.body, "Hello world") > p.measureText(.body, "Hi"));
    try std.testing.expect(p.measureText(.mono, "MMMM") == p.measureText(.mono, "iiii"));

    const d1 = (NativeWidgetDesc{
        .wid = 42,
        .kind = .button,
        .bounds = a,
        .clip_rect = a,
    }).withText("Save");
    const d2 = (NativeWidgetDesc{
        .wid = 42,
        .kind = .button,
        .bounds = a,
        .clip_rect = a,
    }).withText("Save!");
    try std.testing.expectEqual(NativeWidgetDesc.computeDigest(&.{d1}), NativeWidgetDesc.computeDigest(&.{d1}));
    try std.testing.expect(NativeWidgetDesc.computeDigest(&.{d1}) != NativeWidgetDesc.computeDigest(&.{d2}));
}
