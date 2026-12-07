//! Cross-backend UX contracts (`BackendMode`, `FontRole`, `FontSizes`, `ThemePalette`, `UxMetrics`)
//! shared by Skia and platform-native backends to keep layout and visual tokens consistent.

const std = @import("std");
const Color = @import("color.zig").Color;

pub const BackendMode = enum(u8) {
    /// Custom GPU/raster Skia rendering for all widgets and containers.
    skia = 0,
    /// Platform-native widgets (e.g. AppKit NSButton/NSTextField/NSSlider/NSView) without requiring Skia canvas.
    native = 1,
    /// Hybrid mode: Skia surfaces/containers + custom views alongside platform-native interactive controls.
    hybrid = 2,

    pub fn parse(str: []const u8) ?BackendMode {
        if (std.mem.eql(u8, str, "skia")) return .skia;
        if (std.mem.eql(u8, str, "native")) return .native;
        if (std.mem.eql(u8, str, "hybrid")) return .hybrid;
        return null;
    }
};

pub const AppearanceMode = enum(u8) {
    dark = 0,
    light = 1,
    system = 2,

    pub fn parse(str: []const u8) ?AppearanceMode {
        if (std.mem.eql(u8, str, "dark")) return .dark;
        if (std.mem.eql(u8, str, "light")) return .light;
        if (std.mem.eql(u8, str, "system")) return .system;
        return null;
    }
};

pub const FontRole = enum(u8) {
    h1 = 0,
    h2 = 1,
    h3 = 2,
    title = 3,
    body = 4,
    body_bold = 5,
    body_italic = 6,
    body_bold_italic = 7,
    mono = 8,
    code = 9,

    pub fn isMono(self: FontRole) bool {
        return self == .mono or self == .code;
    }

    pub fn isBold(self: FontRole) bool {
        return self == .h1 or self == .h2 or self == .h3 or self == .title or self == .body_bold or self == .body_bold_italic;
    }

    pub fn isItalic(self: FontRole) bool {
        return self == .body_italic or self == .body_bold_italic;
    }
};

pub const FontSizes = extern struct {
    h1: f32 = 22.0,
    h2: f32 = 17.5,
    h3: f32 = 14.5,
    title: f32 = 15.0,
    body: f32 = 13.5,
    mono: f32 = 12.0,
    code: f32 = 13.0,

    pub fn sizeForRole(self: FontSizes, role: FontRole) f32 {
        return switch (role) {
            .h1 => self.h1,
            .h2 => self.h2,
            .h3 => self.h3,
            .title => self.title,
            .body, .body_bold, .body_italic, .body_bold_italic => self.body,
            .mono => self.mono,
            .code => self.code,
        };
    }

    /// Deterministic pure-Zig text width estimation when no Skia or OS font metrics are available.
    pub fn estimateTextWidth(self: FontSizes, role: FontRole, text: []const u8) f32 {
        if (text.len == 0) return 0.0;
        const size = self.sizeForRole(role);
        const is_mono = role.isMono();
        const bold_scale: f32 = if (!is_mono and role.isBold()) 1.04 else 1.0;

        var units: f32 = 0.0;
        var i: usize = 0;
        while (i < text.len) {
            const b = text[i];
            const cp_len: usize = if (b < 0x80)
                1
            else if ((b & 0xE0) == 0xC0)
                2
            else if ((b & 0xF0) == 0xE0)
                3
            else if ((b & 0xF8) == 0xF0)
                4
            else
                1;
            const step = @min(cp_len, text.len - i);
            if (is_mono) {
                units += 0.60;
            } else if (step > 1) {
                units += if (step >= 4) 0.95 else 0.62;
            } else {
                const factor: f32 = switch (b) {
                    'i', 'l', 'I', '!', '|', '.', ',', ':', ';', '\'' => 0.28,
                    ' ', 'f', 'j', 'r', 't', '(', ')', '[', ']', '{', '}', '/', '\\', '-', '"' => 0.36,
                    'm', 'w', 'M', 'W', '@', '%', '&' => 0.80,
                    'A'...'H', 'J'...'L', 'N'...'V', 'X'...'Z', '0'...'9' => 0.62,
                    else => 0.53,
                };
                units += factor * bold_scale;
            }
            i += step;
        }
        return units * size;
    }
};

pub const ThemePalette = extern struct {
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

    pub const dark: ThemePalette = .{};
    pub const light: ThemePalette = .{
        .bg_canvas = Color.rgb(244, 245, 247),
        .bg_panel = Color.rgb(235, 237, 240),
        .bg_card = Color.rgb(255, 255, 255),
        .border_subtle = Color.argb(200, 205, 210, 217),
        .text_primary = Color.rgb(24, 26, 30),
        .text_muted = Color.rgb(100, 106, 116),
        .accent = Color.rgb(0, 112, 204),
        .accent_hover = Color.rgb(24, 130, 224),
        .accent_active = Color.rgb(0, 90, 168),
        .control_bg = Color.rgb(226, 229, 234),
        .control_hover = Color.rgb(212, 217, 224),
        .danger = Color.rgb(214, 48, 49),
        .warning = Color.rgb(184, 134, 11),
        .success = Color.rgb(34, 139, 64),
    };

    pub const macos_light: ThemePalette = .{
        .bg_canvas = Color.rgb(245, 245, 247),
        .bg_panel = Color.rgb(242, 243, 247),
        .bg_card = Color.rgb(255, 255, 255),
        .border_subtle = Color.argb(210, 214, 214, 220),
        .text_primary = Color.rgb(29, 29, 31),
        .text_muted = Color.rgb(110, 110, 115),
        .accent = Color.rgb(0, 122, 255),
        .accent_hover = Color.rgb(0, 110, 235),
        .accent_active = Color.rgb(0, 98, 204),
        .control_bg = Color.rgb(232, 234, 240),
        .control_hover = Color.rgb(242, 242, 247),
        .danger = Color.rgb(255, 59, 48),
        .warning = Color.rgb(255, 149, 0),
        .success = Color.rgb(52, 199, 89),
    };

    pub const macos_dark: ThemePalette = .{
        .bg_canvas = Color.rgb(28, 28, 30),
        .bg_panel = Color.rgb(39, 41, 46),
        .bg_card = Color.rgb(50, 52, 59),
        .border_subtle = Color.argb(210, 68, 71, 80),
        .text_primary = Color.rgb(245, 245, 247),
        .text_muted = Color.rgb(152, 152, 157),
        .accent = Color.rgb(10, 132, 255),
        .accent_hover = Color.rgb(64, 156, 255),
        .accent_active = Color.rgb(0, 112, 224),
        .control_bg = Color.rgb(60, 63, 71),
        .control_hover = Color.rgb(74, 78, 88),
        .danger = Color.rgb(255, 69, 58),
        .warning = Color.rgb(255, 159, 10),
        .success = Color.rgb(48, 209, 88),
    };

    pub const catppuccin_mocha: ThemePalette = .{
        .bg_canvas = Color.rgb(30, 30, 46), // #1e1e2e Base
        .bg_panel = Color.rgb(24, 24, 37), // #181825 Mantle
        .bg_card = Color.rgb(49, 50, 68), // #313244 Surface0
        .border_subtle = Color.argb(200, 69, 71, 90), // #45475a Surface1
        .text_primary = Color.rgb(205, 214, 244), // #cdd6f4 Text
        .text_muted = Color.rgb(166, 173, 200), // #a6adc8 Subtext0
        .accent = Color.rgb(137, 180, 250), // #89b4fa Blue
        .accent_hover = Color.rgb(180, 190, 254), // #b4befe Lavender
        .accent_active = Color.rgb(116, 199, 236), // #74c7ec Sapphire
        .control_bg = Color.rgb(49, 50, 68), // #313244 Surface0
        .control_hover = Color.rgb(69, 71, 90), // #45475a Surface1
        .danger = Color.rgb(243, 139, 168), // #f38ba8 Red
        .warning = Color.rgb(249, 226, 175), // #f9e2af Yellow
        .success = Color.rgb(166, 227, 161), // #a6e3a1 Green
    };

    pub const catppuccin_latte: ThemePalette = .{
        .bg_canvas = Color.rgb(239, 241, 245), // #eff1f5 Base
        .bg_panel = Color.rgb(230, 233, 239), // #e6e9ef Mantle
        .bg_card = Color.rgb(255, 255, 255), // Elevated card
        .border_subtle = Color.argb(200, 188, 192, 204), // #bcc0cc Surface1
        .text_primary = Color.rgb(76, 79, 105), // #4c4f69 Text
        .text_muted = Color.rgb(108, 111, 133), // #6c6f85 Subtext0
        .accent = Color.rgb(30, 102, 245), // #1e66f5 Blue
        .accent_hover = Color.rgb(114, 135, 253), // #7287fd Lavender
        .accent_active = Color.rgb(32, 159, 181), // #209fb5 Sapphire
        .control_bg = Color.rgb(204, 208, 218), // #ccd0da Surface0
        .control_hover = Color.rgb(188, 192, 204), // #bcc0cc Surface1
        .danger = Color.rgb(210, 15, 57), // #d20f39 Red
        .warning = Color.rgb(223, 142, 29), // #df8e1d Yellow
        .success = Color.rgb(64, 160, 43), // #40a02b Green
    };

    pub const tokyo_night: ThemePalette = .{
        .bg_canvas = Color.rgb(26, 27, 38), // #1a1b26
        .bg_panel = Color.rgb(22, 22, 30), // #16161e
        .bg_card = Color.rgb(36, 40, 59), // #24283b Storm
        .border_subtle = Color.argb(200, 59, 66, 97), // #3b4261
        .text_primary = Color.rgb(192, 202, 245), // #c0caf5
        .text_muted = Color.rgb(122, 132, 174), // #7a84ae
        .accent = Color.rgb(122, 162, 247), // #7aa2f7
        .accent_hover = Color.rgb(125, 207, 255), // #7dcfff
        .accent_active = Color.rgb(61, 89, 161), // #3d59a1
        .control_bg = Color.rgb(41, 46, 66), // #292e42
        .control_hover = Color.rgb(59, 66, 97), // #3b4261
        .danger = Color.rgb(247, 118, 142), // #f7768e
        .warning = Color.rgb(224, 175, 104), // #e0af68
        .success = Color.rgb(158, 206, 106), // #9ece6a
    };

    pub const dracula: ThemePalette = .{
        .bg_canvas = Color.rgb(40, 42, 54), // #282a36
        .bg_panel = Color.rgb(33, 34, 44), // #21222c
        .bg_card = Color.rgb(52, 55, 70), // #343746
        .border_subtle = Color.argb(200, 68, 71, 90), // #44475a
        .text_primary = Color.rgb(248, 248, 242), // #f8f8f2
        .text_muted = Color.rgb(148, 163, 184), // Muted foreground
        .accent = Color.rgb(189, 147, 249), // #bd93f9 Purple
        .accent_hover = Color.rgb(255, 121, 198), // #ff79c6 Pink
        .accent_active = Color.rgb(154, 114, 214),
        .control_bg = Color.rgb(68, 71, 90), // #44475a
        .control_hover = Color.rgb(86, 90, 114),
        .danger = Color.rgb(255, 85, 85), // #ff5555
        .warning = Color.rgb(241, 250, 140), // #f1fa8c
        .success = Color.rgb(80, 250, 123), // #50fa7b
    };

    pub const nord: ThemePalette = .{
        .bg_canvas = Color.rgb(46, 52, 64), // #2e3440 nord0
        .bg_panel = Color.rgb(36, 41, 51), // Darker nord0
        .bg_card = Color.rgb(59, 66, 82), // #3b4252 nord1
        .border_subtle = Color.argb(200, 76, 86, 106), // #4c566a nord3
        .text_primary = Color.rgb(236, 239, 244), // #eceff4 nord6
        .text_muted = Color.rgb(216, 222, 233), // #d8dee9 nord4
        .accent = Color.rgb(136, 192, 208), // #88c0d0 nord8
        .accent_hover = Color.rgb(143, 188, 187), // #8fbcbb nord7
        .accent_active = Color.rgb(94, 129, 172), // #5e81ac nord10
        .control_bg = Color.rgb(67, 76, 94), // #434c5e nord2
        .control_hover = Color.rgb(76, 86, 106), // #4c566a nord3
        .danger = Color.rgb(191, 97, 106), // #bf616a nord11
        .warning = Color.rgb(235, 203, 139), // #ebcb8b nord13
        .success = Color.rgb(163, 190, 140), // #a3be8c nord14
    };

    pub const gruvbox_dark: ThemePalette = .{
        .bg_canvas = Color.rgb(40, 40, 40), // #282828 dark0
        .bg_panel = Color.rgb(29, 32, 33), // #1d2021 dark0_hard
        .bg_card = Color.rgb(60, 56, 54), // #3c3836 dark1
        .border_subtle = Color.argb(200, 80, 73, 69), // #504945 dark2
        .text_primary = Color.rgb(235, 219, 178), // #ebdbb2 light1
        .text_muted = Color.rgb(168, 153, 132), // #a89984 light4
        .accent = Color.rgb(254, 128, 25), // #fe8019 bright_orange
        .accent_hover = Color.rgb(250, 189, 47), // #fabd2f bright_yellow
        .accent_active = Color.rgb(214, 93, 14), // #d65d0e orange
        .control_bg = Color.rgb(60, 56, 54), // #3c3836 dark1
        .control_hover = Color.rgb(80, 73, 69), // #504945 dark2
        .danger = Color.rgb(251, 73, 52), // #fb4934 bright_red
        .warning = Color.rgb(250, 189, 47), // #fabd2f bright_yellow
        .success = Color.rgb(184, 187, 38), // #b8bb26 bright_green
    };

    pub const one_dark: ThemePalette = .{
        .bg_canvas = Color.rgb(40, 44, 52), // #282c34
        .bg_panel = Color.rgb(33, 37, 43), // #21252b
        .bg_card = Color.rgb(44, 49, 60), // #2c313c
        .border_subtle = Color.argb(200, 62, 68, 81), // #3e4451
        .text_primary = Color.rgb(171, 178, 191), // #abb2bf
        .text_muted = Color.rgb(127, 132, 142), // #7f848e
        .accent = Color.rgb(97, 175, 239), // #61afef
        .accent_hover = Color.rgb(86, 182, 194), // #56b6c2
        .accent_active = Color.rgb(59, 132, 196),
        .control_bg = Color.rgb(53, 59, 69), // #353b45
        .control_hover = Color.rgb(62, 68, 81), // #3e4451
        .danger = Color.rgb(224, 108, 117), // #e06c75
        .warning = Color.rgb(229, 192, 123), // #e5c07b
        .success = Color.rgb(152, 195, 121), // #98c379
    };

    pub const rose_pine: ThemePalette = .{
        .bg_canvas = Color.rgb(25, 23, 36), // #191724 Base
        .bg_panel = Color.rgb(31, 29, 46), // #1f1d2e Surface
        .bg_card = Color.rgb(38, 35, 58), // #26233a Overlay
        .border_subtle = Color.argb(200, 64, 61, 82), // #403d52 Highlight Med
        .text_primary = Color.rgb(224, 222, 244), // #e0def4 Text
        .text_muted = Color.rgb(144, 140, 170), // #908caa Subtle
        .accent = Color.rgb(196, 167, 231), // #c4a7e7 Iris
        .accent_hover = Color.rgb(235, 188, 186), // #ebbcba Rose
        .accent_active = Color.rgb(156, 207, 216), // #9ccfd8 Foam
        .control_bg = Color.rgb(38, 35, 58), // #26233a Overlay
        .control_hover = Color.rgb(64, 61, 82), // #403d52
        .danger = Color.rgb(235, 111, 146), // #eb6f92 Love
        .warning = Color.rgb(246, 193, 119), // #f6c177 Gold
        .success = Color.rgb(49, 116, 143), // #31748f Pine
    };

    pub const solarized_dark: ThemePalette = .{
        .bg_canvas = Color.rgb(0, 43, 54), // #002b36 base03
        .bg_panel = Color.rgb(7, 54, 66), // #073642 base02
        .bg_card = Color.rgb(12, 66, 80),
        .border_subtle = Color.argb(200, 88, 110, 117), // #586e75 base01
        .text_primary = Color.rgb(147, 161, 161), // #93a1a1 base1
        .text_muted = Color.rgb(101, 123, 131), // #657b83 base00
        .accent = Color.rgb(38, 139, 210), // #268bd2 blue
        .accent_hover = Color.rgb(42, 161, 152), // #2aa198 cyan
        .accent_active = Color.rgb(28, 108, 165),
        .control_bg = Color.rgb(7, 54, 66), // #073642
        .control_hover = Color.rgb(18, 76, 92),
        .danger = Color.rgb(220, 50, 47), // #dc322f red
        .warning = Color.rgb(181, 137, 0), // #b58900 yellow
        .success = Color.rgb(133, 153, 0), // #859900 green
    };

    pub const solarized_light: ThemePalette = .{
        .bg_canvas = Color.rgb(253, 246, 227), // #fdf6e3 base3
        .bg_panel = Color.rgb(238, 232, 213), // #eee8d5 base2
        .bg_card = Color.rgb(255, 251, 240),
        .border_subtle = Color.argb(200, 147, 161, 161), // #93a1a1 base1
        .text_primary = Color.rgb(88, 110, 117), // #586e75 base01
        .text_muted = Color.rgb(131, 148, 150), // #839496 base0
        .accent = Color.rgb(38, 139, 210), // #268bd2 blue
        .accent_hover = Color.rgb(42, 161, 152), // #2aa198 cyan
        .accent_active = Color.rgb(28, 108, 165),
        .control_bg = Color.rgb(238, 232, 213), // #eee8d5 base2
        .control_hover = Color.rgb(225, 218, 198),
        .danger = Color.rgb(220, 50, 47), // #dc322f red
        .warning = Color.rgb(181, 137, 0), // #b58900 yellow
        .success = Color.rgb(133, 153, 0), // #859900 green
    };

    pub fn forPreset(preset: ThemePreset) ThemePalette {
        return switch (preset) {
            .default_dark => dark,
            .default_light => light,
            .macos_dark => macos_dark,
            .macos_light => macos_light,
            .catppuccin_mocha => catppuccin_mocha,
            .catppuccin_latte => catppuccin_latte,
            .tokyo_night => tokyo_night,
            .dracula => dracula,
            .nord => nord,
            .gruvbox_dark => gruvbox_dark,
            .one_dark => one_dark,
            .rose_pine => rose_pine,
            .solarized_dark => solarized_dark,
            .solarized_light => solarized_light,
        };
    }
};

pub const ThemePreset = enum(u8) {
    default_dark,
    default_light,
    macos_dark,
    macos_light,
    catppuccin_mocha,
    catppuccin_latte,
    tokyo_night,
    dracula,
    nord,
    gruvbox_dark,
    one_dark,
    rose_pine,
    solarized_dark,
    solarized_light,

    pub const all = [_]ThemePreset{
        .default_dark,
        .default_light,
        .macos_dark,
        .macos_light,
        .catppuccin_mocha,
        .catppuccin_latte,
        .tokyo_night,
        .dracula,
        .nord,
        .gruvbox_dark,
        .one_dark,
        .rose_pine,
        .solarized_dark,
        .solarized_light,
    };

    pub fn label(self: ThemePreset) []const u8 {
        return switch (self) {
            .default_dark => "Dark+ (Default)",
            .default_light => "Light+ (Default)",
            .macos_dark => "macOS Dark",
            .macos_light => "macOS Light",
            .catppuccin_mocha => "Catppuccin Mocha",
            .catppuccin_latte => "Catppuccin Latte",
            .tokyo_night => "Tokyo Night",
            .dracula => "Dracula",
            .nord => "Nord",
            .gruvbox_dark => "Gruvbox Dark",
            .one_dark => "One Dark",
            .rose_pine => "Rosé Pine",
            .solarized_dark => "Solarized Dark",
            .solarized_light => "Solarized Light",
        };
    }

    pub fn isDark(self: ThemePreset) bool {
        return switch (self) {
            .default_light, .macos_light, .catppuccin_latte, .solarized_light => false,
            else => true,
        };
    }

    pub fn next(self: ThemePreset) ThemePreset {
        const idx = @intFromEnum(self);
        return @enumFromInt((idx + 1) % all.len);
    }
};

/// Shared widget geometry and spacing tokens ensuring consistent layout across Skia and native backends.
pub const UxMetrics = extern struct {
    heading_h: f32 = 30.0,
    heading_baseline_y: f32 = 23.0,
    label_h: f32 = 20.0,
    label_baseline_y: f32 = 15.0,
    badge_h: f32 = 24.0,
    badge_pad_x: f32 = 10.0,
    badge_radius: f32 = 12.0,
    button_h: f32 = 36.0,
    compact_button_h: f32 = 28.0,
    button_pad_x: f32 = 12.0,
    tab_h: f32 = 36.0,
    toggle_h: f32 = 30.0,
    toggle_pill_w: f32 = 42.0,
    toggle_pill_h: f32 = 22.0,
    slider_h: f32 = 46.0,
    dropdown_h: f32 = 28.0,
    text_field_h: f32 = 30.0,
    field_pad_x: f32 = 9.0,
    card_radius: f32 = 8.0,
    control_radius: f32 = 5.5,
};
