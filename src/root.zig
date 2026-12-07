//! Standalone two-phase native application framework with zig-high ergonomics and dual Skia/native backends.
pub const graphics = @import("graphics");
pub const skia = @import("skia");
pub const platform = @import("platform");
pub const ui = @import("ui");
pub const high = @import("zhigh");
pub const Context = ui.Context;
pub const PlatformContext = platform.PlatformContext;
pub const InlineString = platform.InlineString;
pub const BackendMode = graphics.BackendMode;
pub const AppearanceMode = graphics.AppearanceMode;
pub const SyntaxLanguage = graphics.SyntaxLanguage;
pub const UxMetrics = graphics.UxMetrics;
pub const FontRole = graphics.FontRole;
pub const Painter = graphics.Painter;
pub const NativeWidgetBackend = graphics.NativeWidgetBackend;
pub const Theme = ui.Theme;
pub const ThemePreset = ui.ThemePreset;
pub const SyntaxPalette = ui.SyntaxPalette;
pub const View = ui.View;
pub const CommandQueue = ui.CommandQueue;
pub const isSafeCapture = ui.isSafeCapture;
pub const FlexSize = ui.FlexSize;
pub const ElideMode = ui.ElideMode;
pub const TextEditorBuffer = ui.TextEditorBuffer;
pub const TextEditorState = ui.TextEditorState;
pub const TextEditorOptions = ui.TextEditorOptions;
pub const TextEditorResult = ui.TextEditorResult;
pub const renderToPng = ui.renderToPng;
pub const App = @import("application.zig").App;
pub const String = high.String;
pub const List = high.List;
pub const Table = high.Table;
pub const Pool = high.Pool;
pub const Handle = high.Handle;
pub const Fn = high.Fn;
pub const bind = high.bind;
pub const op = high.op;

test {
    _ = @import("application.zig");
    if (skia.enable_skia) {
        _ = @import("header_test.zig");
    }
}
