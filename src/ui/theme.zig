//! Color palette and visual styling constants for the UI widget toolkit.

const graphics = @import("graphics");
const Color = graphics.Color;
pub const ThemePreset = graphics.ThemePreset;
pub const SyntaxPalette = graphics.SyntaxPalette;

pub const Theme = struct {
    bg_canvas: u32 = Color.rgb(18, 19, 20),
    bg_panel: u32 = Color.rgb(25, 26, 27),
    bg_card: u32 = Color.rgb(34, 35, 37),
    border_subtle: u32 = Color.argb(180, 43, 45, 48),
    text_primary: u32 = Color.rgb(228, 230, 235),
    text_muted: u32 = Color.rgb(140, 144, 151),
    accent: u32 = Color.rgb(0, 127, 212),
    accent_hover: u32 = Color.rgb(56, 139, 253),
    accent_active: u32 = Color.rgb(0, 102, 180),
    control_bg: u32 = Color.rgb(42, 44, 46),
    control_hover: u32 = Color.rgb(55, 57, 60),
    danger: u32 = Color.rgb(241, 76, 76),
    warning: u32 = Color.rgb(204, 167, 0),
    success: u32 = Color.rgb(46, 160, 67),
    syntax: SyntaxPalette = SyntaxPalette.forPreset(.default_dark),

    pub const dark: Theme = fromPreset(.default_dark);
    pub const light: Theme = fromPreset(.default_light);
    pub const macos_light: Theme = fromPreset(.macos_light);
    pub const macos_dark: Theme = fromPreset(.macos_dark);
    pub const catppuccin_mocha: Theme = fromPreset(.catppuccin_mocha);
    pub const catppuccin_latte: Theme = fromPreset(.catppuccin_latte);
    pub const tokyo_night: Theme = fromPreset(.tokyo_night);
    pub const dracula: Theme = fromPreset(.dracula);
    pub const nord: Theme = fromPreset(.nord);
    pub const gruvbox_dark: Theme = fromPreset(.gruvbox_dark);
    pub const one_dark: Theme = fromPreset(.one_dark);
    pub const rose_pine: Theme = fromPreset(.rose_pine);
    pub const solarized_dark: Theme = fromPreset(.solarized_dark);
    pub const solarized_light: Theme = fromPreset(.solarized_light);

    pub fn fromPreset(preset: ThemePreset) Theme {
        var t = fromPalette(graphics.ThemePalette.forPreset(preset));
        t.syntax = SyntaxPalette.forPreset(preset);
        return t;
    }

    pub fn forMacos(is_dark: bool) Theme {
        return if (is_dark) macos_dark else macos_light;
    }

    pub fn toPalette(self: Theme) graphics.ThemePalette {
        return .{
            .bg_canvas = self.bg_canvas,
            .bg_panel = self.bg_panel,
            .bg_card = self.bg_card,
            .border_subtle = self.border_subtle,
            .text_primary = self.text_primary,
            .text_muted = self.text_muted,
            .accent = self.accent,
            .accent_hover = self.accent_hover,
            .accent_active = self.accent_active,
            .control_bg = self.control_bg,
            .control_hover = self.control_hover,
            .danger = self.danger,
            .warning = self.warning,
            .success = self.success,
        };
    }

    pub fn fromPalette(p: graphics.ThemePalette) Theme {
        return .{
            .bg_canvas = p.bg_canvas,
            .bg_panel = p.bg_panel,
            .bg_card = p.bg_card,
            .border_subtle = p.border_subtle,
            .text_primary = p.text_primary,
            .text_muted = p.text_muted,
            .accent = p.accent,
            .accent_hover = p.accent_hover,
            .accent_active = p.accent_active,
            .control_bg = p.control_bg,
            .control_hover = p.control_hover,
            .danger = p.danger,
            .warning = p.warning,
            .success = p.success,
        };
    }
};

test "ThemePreset: all presets produce valid Theme and SyntaxPalette" {
    const std = @import("std");
    try std.testing.expectEqual(@as(usize, 14), ThemePreset.all.len);
    for (ThemePreset.all) |preset| {
        const t = Theme.fromPreset(preset);
        try std.testing.expect(preset.label().len > 0);
        try std.testing.expect(t.bg_canvas != t.text_primary);
        try std.testing.expect(t.syntax.normal != 0);
        try std.testing.expect(t.syntax.keyword != 0);
        const roundtrip = Theme.fromPalette(t.toPalette());
        try std.testing.expectEqual(t.bg_canvas, roundtrip.bg_canvas);
        try std.testing.expectEqual(t.accent, roundtrip.accent);
    }
    try std.testing.expect(ThemePreset.catppuccin_mocha.isDark());
    try std.testing.expect(!ThemePreset.catppuccin_latte.isDark());
    try std.testing.expect(!ThemePreset.solarized_light.isDark());
    try std.testing.expectEqual(ThemePreset.default_dark, ThemePreset.solarized_light.next());
}
