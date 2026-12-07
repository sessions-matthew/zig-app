//! Reusable Application-Agnostic Command, Shortcut, and Fuzzy-Search Registry (`command_registry.zig`).
//!
//! Provides:
//!   - `Shortcut`: Declarative keyboard shortcut specification with `matches` and human-readable `format`.
//!   - `CommandEntry`: Generic comptime command specification struct parameterized on `IdType`, `CategoryType`, and `StateType`.
//!   - `indexOfIgnoreCasePos`, `containsIgnoreCase`, `fuzzyScore`: Fast zero-allocation ASCII case-insensitive and subsequence matching.
//!   - `matchesCommandQuery` & `scoreCommandMatch`: Multi-field command palette query matching and ranking (prefix, word-boundary, substring, subsequence).
//!   - `matchShortcutInTable`: Generic table-driven shortcut dispatcher.

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const root = @import("root.zig");
pub const Context = root.Context;
pub const KeyCode = platform.KeyCode;
pub const KeyEvent = platform.KeyEvent;

/// Returns `true` when the active build target treats `Cmd` and `Ctrl` as separate physical keys.
pub fn isAppleOs() bool {
    return builtin.os.tag == .macos or builtin.os.tag == .ios;
}

/// Returns `true` when `kev` is a `Ctrl+<key>` terminal control sequence that should be reserved
/// for the focused terminal instead of dispatching non-terminal IDE shortcuts.
pub fn isTerminalReservedCtrlEventForOs(kev: KeyEvent, is_apple_os: bool) bool {
    if (is_apple_os) {
        return kev.ctrl and !kev.cmd;
    }
    return kev.ctrl and !kev.shift and !kev.alt and (kev.key.toCtrlByte() != null);
}

/// Returns `true` when `kev` should be reserved for a focused terminal on the current OS.
pub fn isTerminalReservedCtrlEvent(kev: KeyEvent) bool {
    return isTerminalReservedCtrlEventForOs(kev, isAppleOs());
}

/// Matches `kev` against `spec`, treating `.cmd = true` strictly on Apple OSes while keeping
/// `Cmd`/`Ctrl` equivalence on non-Apple desktops for command tables (`KeybindingTable` & `COMMANDS`).
pub fn shortcutMatchesEvent(spec: Shortcut, kev: KeyEvent, is_apple_os: bool) bool {
    if (kev.key != spec.key or kev.shift != spec.shift or kev.alt != spec.alt) return false;
    if (spec.cmd_or_ctrl) {
        if (is_apple_os) return kev.cmd and !kev.ctrl;
        return kev.cmd or kev.ctrl;
    }
    if (spec.cmd and !spec.ctrl) {
        if (is_apple_os) return kev.cmd and !kev.ctrl;
        return kev.cmd or kev.ctrl;
    }
    return kev.cmd == spec.cmd and kev.ctrl == spec.ctrl;
}

/// Matches `kev` against `spec` for legacy `ui.Context.shortcut(.{ .key = ... })` callers where bare
/// specs (with no explicit modifier fields) represent the primary platform command modifier (`Cmd`/`Ctrl`).
pub fn contextShortcutMatchesEvent(spec: Shortcut, kev: KeyEvent, is_apple_os: bool) bool {
    if (!spec.cmd and !spec.ctrl and !spec.alt and !spec.cmd_or_ctrl) {
        if (kev.key != spec.key or kev.shift != spec.shift or kev.alt) return false;
        if (is_apple_os) return kev.cmd and !kev.ctrl;
        return kev.cmd or kev.ctrl;
    }
    return shortcutMatchesEvent(spec, kev, is_apple_os);
}

/// Returns the platform-idiomatic name for the primary command modifier (`"Cmd"` on macOS, `"Ctrl"` elsewhere).
pub fn primaryModName() []const u8 {
    return if (builtin.os.tag == .macos) "Cmd" else "Ctrl";
}

/// Platform-parameterized variant of `localizeShortcutLabel` for deterministic cross-platform tests.
pub fn localizeShortcutLabelForOs(label: []const u8, is_macos: bool, buf: []u8) []const u8 {
    if (is_macos or std.mem.indexOf(u8, label, "Cmd+") == null) return label;
    var pos: usize = 0;
    var i: usize = 0;
    while (i < label.len) {
        if (std.mem.startsWith(u8, label[i..], "Cmd+")) {
            pos = appendSliceBounded(buf, pos, "Ctrl+");
            i += 4;
        } else {
            pos = appendSliceBounded(buf, pos, label[i .. i + 1]);
            i += 1;
        }
    }
    return buf[0..pos];
}

/// Rewrites `"Cmd+"` segments in static shortcut display labels (e.g. `"Cmd+Shift+P"`) to `"Ctrl+"`
/// on non-macOS hosts. When no rewrite is needed, returns `label` directly without copying.
pub fn localizeShortcutLabel(label: []const u8, buf: []u8) []const u8 {
    return localizeShortcutLabelForOs(label, builtin.os.tag == .macos, buf);
}

/// Declarative keyboard shortcut specification for `Context.shortcut(...)` and command tables.
pub const Shortcut = struct {
    key: KeyCode,
    cmd: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
    cmd_or_ctrl: bool = false,

    /// Returns `true` when `other` specifies the exact same key and modifier flags.
    pub fn eql(self: Shortcut, other: Shortcut) bool {
        return self.key == other.key and
            self.cmd == other.cmd and
            self.ctrl == other.ctrl and
            self.alt == other.alt and
            self.shift == other.shift and
            self.cmd_or_ctrl == other.cmd_or_ctrl;
    }

    /// Returns `true` when `ev` matches this shortcut's key and modifier combination.
    pub fn matches(self: Shortcut, ev: KeyEvent) bool {
        if (ev.key != self.key) return false;
        if (ev.alt != self.alt) return false;
        if (ev.shift != self.shift) return false;
        if (self.cmd_or_ctrl) {
            return (ev.cmd or ev.ctrl);
        }
        if (ev.cmd != self.cmd) return false;
        if (ev.ctrl != self.ctrl) return false;
        return true;
    }

    /// Formats this shortcut using `primary_mod` (e.g. `"Cmd"` or `"Ctrl"`) for `.cmd`/`.cmd_or_ctrl`
    /// modifiers inside caller-provided `buf` with zero heap allocations.
    pub fn formatWithPrimary(self: Shortcut, primary_mod: []const u8, buf: []u8) []const u8 {
        var pos: usize = 0;
        const use_primary = self.cmd or self.cmd_or_ctrl;
        const primary_is_ctrl = std.mem.eql(u8, primary_mod, "Ctrl");
        if (self.ctrl and !(use_primary and primary_is_ctrl)) {
            pos = appendSliceBounded(buf, pos, "Ctrl+");
        }
        if (self.alt) {
            pos = appendSliceBounded(buf, pos, "Alt+");
        }
        if (self.shift) {
            pos = appendSliceBounded(buf, pos, "Shift+");
        }
        if (use_primary) {
            pos = appendSliceBounded(buf, pos, primary_mod);
            pos = appendSliceBounded(buf, pos, "+");
        }
        pos = appendSliceBounded(buf, pos, keyCodeDisplayName(self.key));
        return buf[0..pos];
    }

    /// Formats this shortcut using the active platform's primary modifier (`"Cmd"` on macOS, `"Ctrl"` elsewhere).
    pub fn formatPlatform(self: Shortcut, buf: []u8) []const u8 {
        return self.formatWithPrimary(primaryModName(), buf);
    }

    /// Formats this shortcut into a canonical `"Cmd+"`-based string (e.g. `"Shift+Cmd+P"`, `"Ctrl+Alt+S"`, `"Alt+Z"`, `"F5"`)
    /// inside caller-provided `buf` with zero heap allocations.
    pub fn format(self: Shortcut, buf: []u8) []const u8 {
        return self.formatWithPrimary("Cmd", buf);
    }

    /// Parses a single shortcut specification string (e.g. `"cmd+shift+b"`, `"shift+cmd+p"`, `"ctrl+alt+s"`, `"f5"`, `"alt+z"`).
    /// Returns `null` if the string cannot be parsed into a valid key and modifiers.
    pub fn parse(str: []const u8) ?Shortcut {
        const trimmed = std.mem.trim(u8, str, " \t\r\n");
        if (trimmed.len == 0) return null;

        var cmd = false;
        var ctrl = false;
        var alt = false;
        var shift = false;
        var cmd_or_ctrl = false;
        var key_opt: ?KeyCode = null;

        var it = std.mem.tokenizeScalar(u8, trimmed, '+');
        while (it.next()) |token| {
            const tok = std.mem.trim(u8, token, " \t\r\n");
            if (tok.len == 0) continue;
            if (std.ascii.eqlIgnoreCase(tok, "cmd") or std.ascii.eqlIgnoreCase(tok, "command") or
                std.ascii.eqlIgnoreCase(tok, "meta") or std.ascii.eqlIgnoreCase(tok, "super") or
                std.ascii.eqlIgnoreCase(tok, "win"))
            {
                cmd = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "ctrl") or std.ascii.eqlIgnoreCase(tok, "control")) {
                ctrl = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "shift")) {
                shift = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "alt") or std.ascii.eqlIgnoreCase(tok, "opt") or
                std.ascii.eqlIgnoreCase(tok, "option"))
            {
                alt = true;
            } else if (std.ascii.eqlIgnoreCase(tok, "cmdorctrl") or std.ascii.eqlIgnoreCase(tok, "ctrlcmd") or
                std.ascii.eqlIgnoreCase(tok, "primary"))
            {
                cmd_or_ctrl = true;
            } else {
                if (key_opt != null) return null;
                key_opt = parseKeyCode(tok);
                if (key_opt == null) return null;
            }
        }

        const key = key_opt orelse return null;
        return Shortcut{
            .key = key,
            .cmd = cmd,
            .ctrl = ctrl,
            .alt = alt,
            .shift = shift,
            .cmd_or_ctrl = cmd_or_ctrl,
        };
    }
};

/// A single shortcut or a two-step keyboard chord sequence (e.g. `"cmd+k cmd+s"`),
/// matching the standard VS Code keybinding chord specification.
pub const KeyChord = struct {
    first: Shortcut,
    second: ?Shortcut = null,

    pub fn init(first: Shortcut, second: ?Shortcut) KeyChord {
        return .{ .first = first, .second = second };
    }

    pub fn single(sc: Shortcut) KeyChord {
        return .{ .first = sc, .second = null };
    }

    /// Parses a VS Code-style keybinding string, supporting single shortcuts (e.g. `"shift+cmd+b"`)
    /// or space-separated chords (e.g. `"cmd+k cmd+s"`).
    pub fn parse(str: []const u8) ?KeyChord {
        const trimmed = std.mem.trim(u8, str, " \t\r\n");
        if (trimmed.len == 0) return null;

        var it = std.mem.tokenizeScalar(u8, trimmed, ' ');
        const first_str = it.next() orelse return null;
        const first_sc = Shortcut.parse(first_str) orelse return null;

        if (it.next()) |second_str| {
            const second_sc = Shortcut.parse(second_str) orelse return null;
            return KeyChord{ .first = first_sc, .second = second_sc };
        }

        return KeyChord{ .first = first_sc, .second = null };
    }

    pub fn isChord(self: KeyChord) bool {
        return self.second != null;
    }

    pub fn matchesFirst(self: KeyChord, ev: KeyEvent) bool {
        return self.first.matches(ev);
    }

    pub fn matchesSecond(self: KeyChord, ev: KeyEvent) bool {
        if (self.second) |sc2| {
            return sc2.matches(ev);
        }
        return false;
    }

    /// Returns `true` when two key chords have identical primary and optional secondary shortcuts.
    pub fn eql(self: KeyChord, other: KeyChord) bool {
        if (!self.first.eql(other.first)) return false;
        if (self.second) |s1| {
            if (other.second) |s2| return s1.eql(s2);
            return false;
        }
        return other.second == null;
    }

    /// Formats the key chord using `primary_mod` (e.g. `"Cmd"` or `"Ctrl"`) into `buf`.
    pub fn formatWithPrimary(self: KeyChord, primary_mod: []const u8, buf: []u8) []const u8 {
        var first_buf: [32]u8 = undefined;
        const first_str = self.first.formatWithPrimary(primary_mod, &first_buf);
        var pos: usize = 0;
        pos = appendSliceBounded(buf, pos, first_str);
        if (self.second) |sc2| {
            var second_buf: [32]u8 = undefined;
            const second_str = sc2.formatWithPrimary(primary_mod, &second_buf);
            pos = appendSliceBounded(buf, pos, " ");
            pos = appendSliceBounded(buf, pos, second_str);
        }
        return buf[0..pos];
    }

    /// Formats the key chord using the active platform's primary modifier (`"Cmd"` on macOS, `"Ctrl"` elsewhere).
    pub fn formatPlatform(self: KeyChord, buf: []u8) []const u8 {
        return self.formatWithPrimary(primaryModName(), buf);
    }

    /// Formats the key chord into canonical `"Cmd+"`-based text (e.g. `"Shift+Cmd+B"` or `"Cmd+K Cmd+S"`).
    pub fn format(self: KeyChord, buf: []u8) []const u8 {
        return self.formatWithPrimary("Cmd", buf);
    }
};

fn appendSliceBounded(buf: []u8, pos: usize, text: []const u8) usize {
    if (pos >= buf.len or text.len == 0) return pos;
    const avail = buf.len - pos;
    const copy_len = @min(avail, text.len);
    @memcpy(buf[pos .. pos + copy_len], text[0..copy_len]);
    return pos + copy_len;
}

/// Returns a concise human-readable keycap name for `key`.
pub fn keyCodeDisplayName(key: KeyCode) []const u8 {
    return switch (key) {
        .none => "",
        .left => "Left",
        .right => "Right",
        .up => "Up",
        .down => "Down",
        .home => "Home",
        .end => "End",
        .page_up => "PageUp",
        .page_down => "PageDown",
        .backspace => "Backspace",
        .delete_forward => "Delete",
        .enter => "Enter",
        .tab => "Tab",
        .escape => "Esc",
        .key_a => "A",
        .key_b => "B",
        .key_c => "C",
        .key_d => "D",
        .key_e => "E",
        .key_f => "F",
        .key_g => "G",
        .key_h => "H",
        .key_i => "I",
        .key_j => "J",
        .key_k => "K",
        .key_l => "L",
        .key_m => "M",
        .key_n => "N",
        .key_o => "O",
        .key_p => "P",
        .key_q => "Q",
        .key_r => "R",
        .key_s => "S",
        .key_t => "T",
        .key_u => "U",
        .key_v => "V",
        .key_w => "W",
        .key_x => "X",
        .key_y => "Y",
        .key_z => "Z",
        .key_0 => "0",
        .key_1 => "1",
        .key_2 => "2",
        .key_3 => "3",
        .key_4 => "4",
        .key_5 => "5",
        .key_6 => "6",
        .key_7 => "7",
        .key_8 => "8",
        .key_9 => "9",
        .key_backslash => "\\",
        .key_slash => "/",
        .key_lbracket => "[",
        .key_rbracket => "]",
        .key_minus => "-",
        .key_space => "Space",
        .f1 => "F1",
        .f2 => "F2",
        .f3 => "F3",
        .f4 => "F4",
        .f5 => "F5",
        .f6 => "F6",
        .f7 => "F7",
        .f8 => "F8",
        .f9 => "F9",
        .f10 => "F10",
        .f11 => "F11",
        .f12 => "F12",
    };
}

/// Parses a string representation of a key into a `KeyCode`.
/// Supports letters (`"a"`..`"z"`), digits (`"0"`..`"9"`), function keys (`"f1"`..`"f12"`),
/// special keys (`"enter"`, `"escape"`, `"tab"`, `"space"`, `"backspace"`, `"delete"`),
/// arrow keys, and punctuation.
pub fn parseKeyCode(name: []const u8) ?KeyCode {
    const s = std.mem.trim(u8, name, " \t\r\n");
    if (s.len == 0) return null;
    if (s.len == 1) {
        const ch = std.ascii.toLower(s[0]);
        return switch (ch) {
            'a' => .key_a,
            'b' => .key_b,
            'c' => .key_c,
            'd' => .key_d,
            'e' => .key_e,
            'f' => .key_f,
            'g' => .key_g,
            'h' => .key_h,
            'i' => .key_i,
            'j' => .key_j,
            'k' => .key_k,
            'l' => .key_l,
            'm' => .key_m,
            'n' => .key_n,
            'o' => .key_o,
            'p' => .key_p,
            'q' => .key_q,
            'r' => .key_r,
            's' => .key_s,
            't' => .key_t,
            'u' => .key_u,
            'v' => .key_v,
            'w' => .key_w,
            'x' => .key_x,
            'y' => .key_y,
            'z' => .key_z,
            '0' => .key_0,
            '1' => .key_1,
            '2' => .key_2,
            '3' => .key_3,
            '4' => .key_4,
            '5' => .key_5,
            '6' => .key_6,
            '7' => .key_7,
            '8' => .key_8,
            '9' => .key_9,
            '\\' => .key_backslash,
            '/' => .key_slash,
            '[' => .key_lbracket,
            ']' => .key_rbracket,
            '-' => .key_minus,
            ' ' => .key_space,
            else => null,
        };
    }

    if (std.ascii.eqlIgnoreCase(s, "enter") or std.ascii.eqlIgnoreCase(s, "return")) return .enter;
    if (std.ascii.eqlIgnoreCase(s, "escape") or std.ascii.eqlIgnoreCase(s, "esc")) return .escape;
    if (std.ascii.eqlIgnoreCase(s, "tab")) return .tab;
    if (std.ascii.eqlIgnoreCase(s, "space") or std.ascii.eqlIgnoreCase(s, "spacebar")) return .key_space;
    if (std.ascii.eqlIgnoreCase(s, "backspace") or std.ascii.eqlIgnoreCase(s, "bksp")) return .backspace;
    if (std.ascii.eqlIgnoreCase(s, "delete") or std.ascii.eqlIgnoreCase(s, "del")) return .delete_forward;
    if (std.ascii.eqlIgnoreCase(s, "left")) return .left;
    if (std.ascii.eqlIgnoreCase(s, "right")) return .right;
    if (std.ascii.eqlIgnoreCase(s, "up")) return .up;
    if (std.ascii.eqlIgnoreCase(s, "down")) return .down;
    if (std.ascii.eqlIgnoreCase(s, "home")) return .home;
    if (std.ascii.eqlIgnoreCase(s, "end")) return .end;
    if (std.ascii.eqlIgnoreCase(s, "pageup") or std.ascii.eqlIgnoreCase(s, "page_up")) return .page_up;
    if (std.ascii.eqlIgnoreCase(s, "pagedown") or std.ascii.eqlIgnoreCase(s, "page_down")) return .page_down;
    if (std.ascii.eqlIgnoreCase(s, "backslash")) return .key_backslash;
    if (std.ascii.eqlIgnoreCase(s, "slash")) return .key_slash;
    if (std.ascii.eqlIgnoreCase(s, "lbracket") or std.ascii.eqlIgnoreCase(s, "bracketleft")) return .key_lbracket;
    if (std.ascii.eqlIgnoreCase(s, "rbracket") or std.ascii.eqlIgnoreCase(s, "bracketright")) return .key_rbracket;
    if (std.ascii.eqlIgnoreCase(s, "minus")) return .key_minus;
    if (std.ascii.eqlIgnoreCase(s, "f1")) return .f1;
    if (std.ascii.eqlIgnoreCase(s, "f2")) return .f2;
    if (std.ascii.eqlIgnoreCase(s, "f3")) return .f3;
    if (std.ascii.eqlIgnoreCase(s, "f4")) return .f4;
    if (std.ascii.eqlIgnoreCase(s, "f5")) return .f5;
    if (std.ascii.eqlIgnoreCase(s, "f6")) return .f6;
    if (std.ascii.eqlIgnoreCase(s, "f7")) return .f7;
    if (std.ascii.eqlIgnoreCase(s, "f8")) return .f8;
    if (std.ascii.eqlIgnoreCase(s, "f9")) return .f9;
    if (std.ascii.eqlIgnoreCase(s, "f10")) return .f10;
    if (std.ascii.eqlIgnoreCase(s, "f11")) return .f11;
    if (std.ascii.eqlIgnoreCase(s, "f12")) return .f12;

    return null;
}

/// Generic comptime command specification struct for building application command registries and palettes.
pub fn CommandEntry(comptime IdType: type, comptime CategoryType: type, comptime StateType: type) type {
    return struct {
        id: IdType,
        title: []const u8,
        category: CategoryType,
        shortcut_label: []const u8 = "",
        shortcut: ?Shortcut = null,
        handler: ?*const fn (state: *StateType, uic: *Context) void = null,
    };
}

/// Generic keybinding entry pairing `CommandId`, `KeyChord`, and `WhenClause`.
pub fn KeybindingEntry(comptime CommandId: type, comptime WhenClause: type) type {
    const default_when: WhenClause = if (@hasField(WhenClause, "always")) .always else @fromBackingInt(@intCast(0));
    return struct {
        command_id: CommandId,
        chord: KeyChord,
        when: WhenClause = default_when,
        is_custom: bool = false,
        is_unbound: bool = false,

        pub fn formatDisplay(self: @This(), buf: []u8) []const u8 {
            return self.chord.format(buf);
        }

        pub fn formatPlatformDisplay(self: @This(), buf: []u8) []const u8 {
            return self.chord.formatPlatform(buf);
        }
    };
}

/// Outcome returned by `KeybindingTable.pollDispatch`.
pub fn KeyDispatchResult(comptime CommandId: type) type {
    return union(enum) {
        none,
        chord_cancelled,
        pending_chord: Shortcut,
        command: CommandId,
    };
}

/// Reusable VS Code-compatible keybinding registry supporting user JSONC overrides,
/// `-command` unbinding, JSON serialization, and stateful two-step chord dispatch.
pub fn KeybindingTable(comptime CommandId: type, comptime WhenClause: type) type {
    const default_when: WhenClause = if (@hasField(WhenClause, "always")) .always else @fromBackingInt(@intCast(0));
    return struct {
        const Self = @This();
        pub const Entry = KeybindingEntry(CommandId, WhenClause);
        pub const DispatchResult = KeyDispatchResult(CommandId);

        entries: std.ArrayListUnmanaged(Entry) = .empty,
        pending_chord: ?Shortcut = null,
        pending_chord_time_ms: i64 = 0,
        chord_timeout_ms: i64 = 1500,

        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            self.entries.deinit(alloc);
        }

        pub fn clear(self: *Self) void {
            self.entries.clearRetainingCapacity();
            self.pending_chord = null;
            self.pending_chord_time_ms = 0;
        }

        pub fn hasBindings(self: *const Self) bool {
            return self.entries.items.len > 0;
        }

        pub fn addDefault(self: *Self, alloc: std.mem.Allocator, entry: Entry) !void {
            var e = entry;
            e.is_custom = false;
            try self.entries.append(alloc, e);
        }

        /// Adds or overrides a keybinding entry; custom bindings are placed at index 0
        /// so they precede default entries.
        pub fn addOrOverride(self: *Self, alloc: std.mem.Allocator, kb: Entry) !void {
            var i: usize = 0;
            while (i < self.entries.items.len) {
                const existing = self.entries.items[i];
                const same_scope = (existing.command_id == kb.command_id) and
                    (existing.when == kb.when or (kb.is_unbound and kb.chord.eql(existing.chord)));
                if (same_scope) {
                    _ = self.entries.orderedRemove(i);
                } else {
                    i += 1;
                }
            }
            if (kb.is_custom) {
                try self.entries.insert(alloc, 0, kb);
            } else {
                try self.entries.append(alloc, kb);
            }
        }

        /// Returns the active (non-unbound) binding for `cmd`, if any.
        pub fn findBindingForCommand(self: *const Self, cmd: CommandId) ?Entry {
            for (self.entries.items) |kb| {
                if (kb.command_id == cmd and !kb.is_unbound) {
                    return kb;
                }
            }
            return null;
        }

        pub fn formatShortcutForCommand(self: *const Self, cmd: CommandId, buf: []u8) ?[]const u8 {
            if (self.findBindingForCommand(cmd)) |kb| {
                return kb.formatDisplay(buf);
            }
            return null;
        }

        pub fn formatPlatformShortcutForCommand(self: *const Self, cmd: CommandId, buf: []u8) ?[]const u8 {
            if (self.findBindingForCommand(cmd)) |kb| {
                return kb.formatPlatformDisplay(buf);
            }
            return null;
        }

        /// Cleans JSONC comments/trailing commas and merges VS Code keybinding entries into the table.
        pub fn loadFromJsonc(
            self: *Self,
            alloc: std.mem.Allocator,
            json_text: []const u8,
            parse_cmd: *const fn ([]const u8) ?CommandId,
            parse_when: *const fn ([]const u8) WhenClause,
        ) usize {
            const cleaned = platform.cleanJsonc(alloc, json_text) catch return 0;
            defer alloc.free(cleaned);

            var parsed = std.json.parseFromSlice(std.json.Value, alloc, cleaned, .{}) catch return 0;
            defer parsed.deinit();

            if (parsed.value != .array) return 0;

            var count: usize = 0;
            for (parsed.value.array.items) |item| {
                if (item != .object) continue;
                const obj = item.object;

                const key_val = obj.get("key") orelse continue;
                if (key_val != .string or key_val.string.len == 0) continue;

                const cmd_val = obj.get("command") orelse continue;
                if (cmd_val != .string or cmd_val.string.len == 0) continue;

                const chord = KeyChord.parse(key_val.string) orelse continue;

                var raw_cmd_str = std.mem.trim(u8, cmd_val.string, " \t\r\n");
                var is_unbound = false;
                if (std.mem.startsWith(u8, raw_cmd_str, "-")) {
                    is_unbound = true;
                    raw_cmd_str = raw_cmd_str[1..];
                }

                const cid = parse_cmd(raw_cmd_str) orelse continue;

                var when_clause: WhenClause = default_when;
                if (obj.get("when")) |w_val| {
                    if (w_val == .string) {
                        when_clause = parse_when(w_val.string);
                    }
                }

                self.addOrOverride(alloc, .{
                    .command_id = cid,
                    .chord = chord,
                    .when = when_clause,
                    .is_custom = true,
                    .is_unbound = is_unbound,
                }) catch continue;

                count += 1;
            }
            return count;
        }

        /// Loads JSONC keybindings from `path_z`, returning `0` if the file is absent or unreadable.
        pub fn loadFromFileZ(
            self: *Self,
            alloc: std.mem.Allocator,
            path_z: [*:0]const u8,
            parse_cmd: *const fn ([]const u8) ?CommandId,
            parse_when: *const fn ([]const u8) WhenClause,
        ) usize {
            const bytes = platform.bundle.readFileAllocZ(alloc, path_z) catch return 0;
            defer alloc.free(bytes);
            if (bytes.len == 0) return 0;
            return self.loadFromJsonc(alloc, bytes, parse_cmd, parse_when);
        }

        /// Serializes active keybindings as an indented VS Code `keybindings.json` array.
        pub fn exportToJson(
            self: *const Self,
            alloc: std.mem.Allocator,
            format_cmd: *const fn (CommandId) []const u8,
            format_when: *const fn (WhenClause) []const u8,
        ) ![]u8 {
            var out: std.Io.Writer.Allocating = .init(alloc);
            errdefer out.deinit();

            var jw: std.json.Stringify = .{
                .writer = &out.writer,
                .options = .{ .whitespace = .indent_2 },
            };
            try jw.beginArray();
            for (self.entries.items) |kb| {
                if (kb.is_unbound) continue;

                var chord_buf: [64]u8 = undefined;
                const chord_str = kb.chord.format(&chord_buf);
                var lower_buf: [64]u8 = undefined;
                const n = @min(chord_str.len, lower_buf.len);
                for (0..n) |i| {
                    lower_buf[i] = std.ascii.toLower(chord_str[i]);
                }

                try jw.beginObject();
                try jw.objectField("key");
                try jw.write(lower_buf[0..n]);
                try jw.objectField("command");
                try jw.write(format_cmd(kb.command_id));
                const when_str = format_when(kb.when);
                if (when_str.len > 0) {
                    try jw.objectField("when");
                    try jw.write(when_str);
                }
                try jw.endObject();
            }
            try jw.endArray();
            try out.writer.writeByte('\n');
            return try out.toOwnedSlice();
        }

        /// Dispatches `.input` pass key events against registered bindings and pending two-step chords.
        pub fn pollDispatch(
            self: *Self,
            uic: *Context,
            reserve_ctrl_for_terminal: bool,
            eval_ctx: anytype,
            comptime eval_when: fn (@TypeOf(eval_ctx), Entry) bool,
        ) DispatchResult {
            if (uic.pass != .input) return .none;
            if (uic.key_events.len == 0) return .none;

            const now_ms: i64 = @intCast(@divTrunc(platform.profiler.nowNs(), std.time.ns_per_ms));
            if (self.pending_chord != null and self.pending_chord_time_ms > 0 and
                now_ms - self.pending_chord_time_ms > self.chord_timeout_ms)
            {
                self.pending_chord = null;
                self.pending_chord_time_ms = 0;
            }

            if (self.pending_chord) |first_sc| {
                const apple_os = isAppleOs();
                for (uic.key_events) |kev| {
                    if (kev.key == .escape) {
                        self.pending_chord = null;
                        self.pending_chord_time_ms = 0;
                        uic.invalidateWindow();
                        return .chord_cancelled;
                    }
                    for (self.entries.items) |kb| {
                        if (kb.is_unbound) continue;
                        if (!kb.chord.isChord()) continue;
                        if (!eval_when(eval_ctx, kb)) continue;
                        const is_term_binding = if (@hasField(WhenClause, "terminal_focus")) (kb.when == .terminal_focus) else false;
                        if (reserve_ctrl_for_terminal and !is_term_binding and isTerminalReservedCtrlEventForOs(kev, apple_os)) continue;

                        if (kb.chord.first.matches(.{
                            .key = first_sc.key,
                            .cmd = first_sc.cmd,
                            .ctrl = first_sc.ctrl,
                            .alt = first_sc.alt,
                            .shift = first_sc.shift,
                        })) {
                            if (kb.chord.second) |sc2| {
                                if (shortcutMatchesEvent(sc2, kev, apple_os)) {
                                    self.pending_chord = null;
                                    self.pending_chord_time_ms = 0;
                                    uic.invalidateWindow();
                                    return .{ .command = kb.command_id };
                                }
                            }
                        }
                    }
                }
                self.pending_chord = null;
                self.pending_chord_time_ms = 0;
            }

            const apple_os = isAppleOs();
            for (self.entries.items) |kb| {
                if (kb.is_unbound) continue;
                if (!eval_when(eval_ctx, kb)) continue;

                const is_term_binding = if (@hasField(WhenClause, "terminal_focus")) (kb.when == .terminal_focus) else false;
                const sc = kb.chord.first;
                var matched = false;
                for (uic.key_events) |kev| {
                    if (reserve_ctrl_for_terminal and !is_term_binding and isTerminalReservedCtrlEventForOs(kev, apple_os)) {
                        continue;
                    }
                    if (shortcutMatchesEvent(sc, kev, apple_os)) {
                        matched = true;
                        break;
                    }
                }

                if (matched) {
                    if (kb.chord.isChord()) {
                        self.pending_chord = sc;
                        self.pending_chord_time_ms = now_ms;
                        uic.invalidateWindow();
                        return .{ .pending_chord = sc };
                    }
                    uic.invalidateWindow();
                    return .{ .command = kb.command_id };
                }
            }

            return .none;
        }
    };
}

/// Finds the first command entry in `table` whose `.shortcut` matches `ev` and returns its index.
pub fn matchShortcutInTable(comptime CmdT: type, table: []const CmdT, ev: KeyEvent) ?usize {
    for (table, 0..) |entry, idx| {
        const sc_field = entry.shortcut;
        const sc_type_info = @typeInfo(@TypeOf(sc_field));
        if (sc_type_info == .optional) {
            if (sc_field) |sc| {
                if (sc.matches(ev)) return idx;
            }
        } else {
            if (sc_field.matches(ev)) return idx;
        }
    }
    return null;
}

/// Returns the first byte index `>= start_index` where `needle` occurs case-insensitively in `haystack`.
/// Uses a fast first-character lower/upper reject before checking remaining bytes.
pub fn indexOfIgnoreCasePos(haystack: []const u8, start_index: usize, needle: []const u8) ?usize {
    if (needle.len == 0 or start_index + needle.len > haystack.len) return null;
    const first_low = std.ascii.toLower(needle[0]);
    const first_up = std.ascii.toUpper(needle[0]);
    const tail = needle[1..];
    const limit = haystack.len - needle.len;
    var i: usize = start_index;
    while (i <= limit) : (i += 1) {
        const ch = haystack[i];
        if (ch == first_low or ch == first_up) {
            if (tail.len == 0 or std.ascii.eqlIgnoreCase(haystack[i + 1 .. i + needle.len], tail)) {
                return i;
            }
        }
    }
    return null;
}

/// Case-insensitive ASCII substring search helper across the UI toolkit and apps.
pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return indexOfIgnoreCasePos(haystack, 0, needle) != null;
}

fn isWordBoundaryChar(ch: u8) bool {
    return ch == '/' or ch == '_' or ch == '-' or ch == '.' or ch == ' ' or ch == ':' or ch == '+';
}

/// Computes a fuzzy subsequence match score (`?i32`) for `query` against `candidate`.
/// Returns `null` if not all non-space characters of `query` appear in order in `candidate`.
/// Awards bonuses for consecutive character runs, word-boundary hits (`/`, `_`, `.`, `-`, `:`, space, camelCase),
/// and early matches.
pub fn fuzzyScore(candidate: []const u8, query: []const u8) ?i32 {
    const trimmed = std.mem.trim(u8, query, " \t");
    if (trimmed.len == 0) return 0;
    if (trimmed.len > candidate.len) return null;

    var score: i32 = 0;
    if (containsIgnoreCase(candidate, trimmed)) {
        score += 60;
    }

    var c_idx: usize = 0;
    var prev_match_idx: ?usize = null;

    for (trimmed) |q_ch| {
        if (q_ch == ' ') continue;
        const q_low = std.ascii.toLower(q_ch);
        var found = false;
        while (c_idx < candidate.len) : (c_idx += 1) {
            const c_ch = candidate[c_idx];
            if (std.ascii.toLower(c_ch) == q_low) {
                score += 10;
                if (c_idx == 0) {
                    score += 18;
                } else {
                    const prev_c = candidate[c_idx - 1];
                    if (isWordBoundaryChar(prev_c)) {
                        score += 15;
                    } else if (std.ascii.isLower(prev_c) and std.ascii.isUpper(c_ch)) {
                        score += 12;
                    }
                }
                if (prev_match_idx) |pm| {
                    if (c_idx == pm + 1) {
                        score += 14;
                    } else {
                        score -= @intCast(@min(@as(usize, 8), c_idx - pm - 1));
                    }
                }
                prev_match_idx = c_idx;
                c_idx += 1;
                found = true;
                break;
            }
        }
        if (!found) return null;
    }
    return score;
}

fn normalizeCommandQuery(raw_query: []const u8) []const u8 {
    var q = std.mem.trim(u8, raw_query, " \t");
    if (std.mem.startsWith(u8, q, ">")) {
        q = std.mem.trim(u8, q[1..], " \t");
    }
    return q;
}

/// Scores a command entry (`title`, `category_str`, `shortcut_label`) against `query`.
/// Ranks prefix matches highest, followed by word-boundary substring matches, general substring matches,
/// fuzzy subsequence matches across `title` or `category: title`, and shortcut matches.
/// Returns `null` if the command does not match `query`.
pub fn scoreCommandMatch(
    title: []const u8,
    category_str: []const u8,
    shortcut_label: []const u8,
    query: []const u8,
) ?i32 {
    const q = normalizeCommandQuery(query);
    if (q.len == 0) return 0;

    var best: ?i32 = null;

    // 1. Score against `title` directly
    if (fuzzyScore(title, q)) |title_sc| {
        var s = title_sc;
        if (title.len >= q.len and std.ascii.eqlIgnoreCase(title[0..q.len], q)) {
            // Exact case-insensitive prefix of title
            s += 100;
        } else if (indexOfIgnoreCasePos(title, 0, q)) |sub_pos| {
            // Substring match inside title: check if it starts on a word boundary (e.g. after "View: " or space)
            if (sub_pos == 0 or isWordBoundaryChar(title[sub_pos - 1])) {
                s += 55;
            } else {
                s += 20;
            }
        }
        best = s;
    }

    // 2. If `title` has a `"Category: Action"` prefix, also check prefix match on the action part after `": "`
    if (std.mem.indexOfPos(u8, title, 0, ": ")) |colon_pos| {
        const action_part = title[colon_pos + 2 ..];
        if (action_part.len >= q.len and std.ascii.eqlIgnoreCase(action_part[0..q.len], q)) {
            const action_sc = (fuzzyScore(action_part, q) orelse 0) + 90;
            best = if (best) |b| @max(b, action_sc) else action_sc;
        }
    }

    // 3. Score against `category_str` and `category_str: title` combined (for multi-word queries spanning category + title)
    if (category_str.len > 0) {
        if (fuzzyScore(category_str, q)) |cat_sc| {
            const weighted_cat = @divTrunc(cat_sc, 3);
            best = if (best) |b| @max(b, weighted_cat) else weighted_cat;
        } else if (!std.mem.startsWith(u8, title, category_str)) {
            var combined_buf: [256]u8 = undefined;
            var pos: usize = 0;
            pos = appendSliceBounded(&combined_buf, pos, category_str);
            pos = appendSliceBounded(&combined_buf, pos, ": ");
            pos = appendSliceBounded(&combined_buf, pos, title);
            const combined = combined_buf[0..pos];
            if (fuzzyScore(combined, q)) |comb_sc| {
                best = if (best) |b| @max(b, comb_sc) else comb_sc;
            }
        }
    }

    // 4. Score against `shortcut_label`
    if (shortcut_label.len > 0) {
        if (containsIgnoreCase(shortcut_label, q)) {
            const sc_score: i32 = if (std.ascii.eqlIgnoreCase(shortcut_label, q)) 95 else 45;
            best = if (best) |b| @max(b, sc_score) else sc_score;
        } else if (fuzzyScore(shortcut_label, q)) |sc_fuzzy| {
            const weighted_sc = sc_fuzzy - 20;
            best = if (best) |b| @max(b, weighted_sc) else weighted_sc;
        }
    }

    return best;
}

/// Returns `true` if a command (`title`, `category_str`, `shortcut_label`) matches `query`
/// via substring or fuzzy subsequence matching.
pub fn matchesCommandQuery(
    title: []const u8,
    category_str: []const u8,
    shortcut_label: []const u8,
    query: []const u8,
) bool {
    return scoreCommandMatch(title, category_str, shortcut_label, query) != null;
}

// ============================================================================
// Unit Tests
// ============================================================================

test "Shortcut.matches and Shortcut.format" {
    const cmd_shift_p = Shortcut{ .key = .key_p, .cmd = true, .shift = true };
    try std.testing.expect(cmd_shift_p.matches(.{ .key = .key_p, .cmd = true, .shift = true }));
    try std.testing.expect(!cmd_shift_p.matches(.{ .key = .key_p, .cmd = true, .shift = false }));
    try std.testing.expect(!cmd_shift_p.matches(.{ .key = .key_p, .ctrl = true, .shift = true }));
    try std.testing.expect(!cmd_shift_p.matches(.{ .key = .key_o, .cmd = true, .shift = true }));

    var fmt_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Shift+Cmd+P", cmd_shift_p.format(&fmt_buf));

    const ctrl_alt_s = Shortcut{ .key = .key_s, .ctrl = true, .alt = true };
    try std.testing.expect(ctrl_alt_s.matches(.{ .key = .key_s, .ctrl = true, .alt = true }));
    try std.testing.expect(!ctrl_alt_s.matches(.{ .key = .key_s, .cmd = true, .alt = true }));
    try std.testing.expectEqualStrings("Ctrl+Alt+S", ctrl_alt_s.format(&fmt_buf));

    const alt_z = Shortcut{ .key = .key_z, .alt = true };
    try std.testing.expect(alt_z.matches(.{ .key = .key_z, .alt = true }));
    try std.testing.expect(!alt_z.matches(.{ .key = .key_z }));
    try std.testing.expectEqualStrings("Alt+Z", alt_z.format(&fmt_buf));

    const bare_f5 = Shortcut{ .key = .f5 };
    try std.testing.expect(bare_f5.matches(.{ .key = .f5 }));
    try std.testing.expect(!bare_f5.matches(.{ .key = .f5, .shift = true }));
    try std.testing.expectEqualStrings("F5", bare_f5.format(&fmt_buf));
}

test "CommandEntry and matchShortcutInTable" {
    const TestId = enum { save, save_as, split_right, refresh };
    const TestCat = enum { file, view };
    const DummyState = struct { count: usize = 0 };
    const Entry = CommandEntry(TestId, TestCat, DummyState);

    const table = [_]Entry{
        .{
            .id = .save_as,
            .title = "Save As New File...",
            .category = .file,
            .shortcut_label = "Shift+Cmd+S",
            .shortcut = .{ .key = .key_s, .cmd = true, .shift = true },
        },
        .{
            .id = .save,
            .title = "Save Active File",
            .category = .file,
            .shortcut_label = "Cmd+S",
            .shortcut = .{ .key = .key_s, .cmd = true },
        },
        .{
            .id = .split_right,
            .title = "Split Editor Right",
            .category = .view,
            .shortcut_label = "Cmd+\\",
            .shortcut = .{ .key = .key_backslash, .cmd = true },
        },
        .{
            .id = .refresh,
            .title = "Refresh Explorer",
            .category = .view,
        },
    };

    try std.testing.expectEqual(@as(?usize, 0), matchShortcutInTable(Entry, &table, .{ .key = .key_s, .cmd = true, .shift = true }));
    try std.testing.expectEqual(@as(?usize, 1), matchShortcutInTable(Entry, &table, .{ .key = .key_s, .cmd = true }));
    try std.testing.expectEqual(@as(?usize, 2), matchShortcutInTable(Entry, &table, .{ .key = .key_backslash, .cmd = true }));
    try std.testing.expectEqual(@as(?usize, null), matchShortcutInTable(Entry, &table, .{ .key = .key_r, .cmd = true }));
}

test "matchesCommandQuery and scoreCommandMatch ranking" {
    // Empty or '>' query matches everything with score 0
    try std.testing.expect(matchesCommandQuery("File: Save Active File", "File", "Cmd+S", ""));
    try std.testing.expect(matchesCommandQuery("File: Save Active File", "File", "Cmd+S", "   >  "));
    try std.testing.expectEqual(@as(?i32, 0), scoreCommandMatch("File: Save Active File", "File", "Cmd+S", ""));

    // Matching by title, category, combined category+title, and shortcut label
    try std.testing.expect(matchesCommandQuery("Save Active File", "File", "Cmd+S", "save"));
    try std.testing.expect(matchesCommandQuery("Save Active File", "File", "Cmd+S", "file save"));
    try std.testing.expect(matchesCommandQuery("Save Active File", "File", "Cmd+S", "cmd+s"));
    try std.testing.expect(matchesCommandQuery("Toggle Word Wrap", "View", "Alt+Z", "twr"));
    try std.testing.expect(!matchesCommandQuery("Save Active File", "File", "Cmd+S", "nonexistent_xyz"));

    // Verify ranking order: prefix match > word-boundary match > fuzzy subsequence match > category-only match
    const prefix_score = scoreCommandMatch("Save Active File", "File", "Cmd+S", "Save").?;
    const word_boundary_score = scoreCommandMatch("Auto Save Settings", "File", "", "Save").?;
    const subsequence_score = scoreCommandMatch("Split Active View Editor", "View", "", "save").?;
    const category_only_score = scoreCommandMatch("Open Recent", "Save", "", "Save").?;

    try std.testing.expect(prefix_score > word_boundary_score);
    try std.testing.expect(word_boundary_score > subsequence_score);
    try std.testing.expect(subsequence_score > category_only_score);
}

test "Shortcut.parse and KeyChord.parse for VS Code keybindings" {
    // 1. Single shortcut parsing
    const sc_build = Shortcut.parse("command+shift+b").?;
    try std.testing.expectEqual(KeyCode.key_b, sc_build.key);
    try std.testing.expect(sc_build.cmd);
    try std.testing.expect(sc_build.shift);
    try std.testing.expect(!sc_build.alt);
    try std.testing.expect(!sc_build.ctrl);

    const sc_build2 = Shortcut.parse("shift+cmd+b").?;
    try std.testing.expectEqual(KeyCode.key_b, sc_build2.key);
    try std.testing.expect(sc_build2.cmd);
    try std.testing.expect(sc_build2.shift);

    const sc_ctrl_b = Shortcut.parse("ctrl+shift+b").?;
    try std.testing.expectEqual(KeyCode.key_b, sc_ctrl_b.key);
    try std.testing.expect(sc_ctrl_b.ctrl);
    try std.testing.expect(sc_ctrl_b.shift);
    try std.testing.expect(!sc_ctrl_b.cmd);

    const sc_f5 = Shortcut.parse("F5").?;
    try std.testing.expectEqual(KeyCode.f5, sc_f5.key);
    try std.testing.expect(!sc_f5.cmd);

    const sc_alt_z = Shortcut.parse("alt+z").?;
    try std.testing.expectEqual(KeyCode.key_z, sc_alt_z.key);
    try std.testing.expect(sc_alt_z.alt);

    // 2. Chords
    const chord_single = KeyChord.parse("cmd+shift+b").?;
    try std.testing.expect(!chord_single.isChord());
    var fmt_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Shift+Cmd+B", chord_single.format(&fmt_buf));

    const chord_seq = KeyChord.parse("cmd+k cmd+s").?;
    try std.testing.expect(chord_seq.isChord());
    try std.testing.expectEqual(KeyCode.key_k, chord_seq.first.key);
    try std.testing.expect(chord_seq.first.cmd);
    try std.testing.expectEqual(KeyCode.key_s, chord_seq.second.?.key);
    try std.testing.expect(chord_seq.second.?.cmd);
    try std.testing.expectEqualStrings("Cmd+K Cmd+S", chord_seq.format(&fmt_buf));

    // 3. parseKeyCode
    try std.testing.expectEqual(KeyCode.enter, parseKeyCode("enter").?);
    try std.testing.expectEqual(KeyCode.escape, parseKeyCode("esc").?);
    try std.testing.expectEqual(KeyCode.tab, parseKeyCode("tab").?);
    try std.testing.expectEqual(KeyCode.key_backslash, parseKeyCode("\\").?);

    // 4. Platform shortcut localization & formatting
    var loc_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Cmd+Shift+P", localizeShortcutLabelForOs("Cmd+Shift+P", true, &loc_buf));
    try std.testing.expectEqualStrings("Ctrl+Shift+P", localizeShortcutLabelForOs("Cmd+Shift+P", false, &loc_buf));
    try std.testing.expectEqualStrings("Ctrl+K Ctrl+S", localizeShortcutLabelForOs("Cmd+K Cmd+S", false, &loc_buf));
    try std.testing.expectEqualStrings("Shift+Ctrl+B", localizeShortcutLabelForOs("Shift+Cmd+B", false, &loc_buf));
    try std.testing.expectEqualStrings("Ctrl+C", localizeShortcutLabelForOs("Ctrl+C", true, &loc_buf));

    try std.testing.expectEqualStrings("Shift+Ctrl+B", chord_single.formatWithPrimary("Ctrl", &fmt_buf));
    try std.testing.expectEqualStrings("Ctrl+K Ctrl+S", chord_seq.formatWithPrimary("Ctrl", &fmt_buf));
}

test "command_registry: KeybindingTable JSONC override/unbind, export roundtrip, and 2-step chord dispatch" {
    const TestCmd = enum { build, save, open_keys };
    const TestWhen = enum {
        always,
        editor_only,

        fn parse(s: []const u8) @This() {
            return if (std.ascii.eqlIgnoreCase(s, "editor")) .editor_only else .always;
        }
        fn format(self: @This()) []const u8 {
            return if (self == .editor_only) "editor" else "";
        }
    };
    const Codec = struct {
        fn parseCmd(s: []const u8) ?TestCmd {
            if (std.mem.eql(u8, s, "test.build")) return .build;
            if (std.mem.eql(u8, s, "test.save")) return .save;
            if (std.mem.eql(u8, s, "test.openKeys")) return .open_keys;
            return null;
        }
        fn fmtCmd(c: TestCmd) []const u8 {
            return switch (c) {
                .build => "test.build",
                .save => "test.save",
                .open_keys => "test.openKeys",
            };
        }
        fn evalWhen(editor_active: bool, entry: KeybindingEntry(TestCmd, TestWhen)) bool {
            return switch (entry.when) {
                .always => true,
                .editor_only => editor_active,
            };
        }
    };

    var table = KeybindingTable(TestCmd, TestWhen){};
    defer table.deinit(std.testing.allocator);

    try table.addDefault(std.testing.allocator, .{
        .command_id = .build,
        .chord = KeyChord.single(.{ .key = .key_b, .cmd = true, .shift = true }),
    });
    try table.addDefault(std.testing.allocator, .{
        .command_id = .save,
        .chord = KeyChord.single(.{ .key = .key_s, .cmd = true }),
        .when = .editor_only,
    });
    try table.addDefault(std.testing.allocator, .{
        .command_id = .open_keys,
        .chord = KeyChord.init(.{ .key = .key_k, .cmd = true }, .{ .key = .key_s, .cmd = true }),
    });

    const jsonc =
        \\// User overrides with trailing commas
        \\[
        \\  {
        \\    "key": "cmd+b",
        \\    "command": "test.build",
        \\  },
        \\  {
        \\    "key": "cmd+s",
        \\    "command": "-test.save",
        \\  },
        \\]
    ;
    const loaded = table.loadFromJsonc(std.testing.allocator, jsonc, Codec.parseCmd, TestWhen.parse);
    try std.testing.expectEqual(@as(usize, 2), loaded);

    var sc_buf: [48]u8 = undefined;
    try std.testing.expectEqualStrings("Cmd+B", table.formatShortcutForCommand(.build, &sc_buf).?);
    try std.testing.expect(table.findBindingForCommand(.save) == null);

    // Export -> clear -> reload roundtrip preserves override
    const exported = try table.exportToJson(std.testing.allocator, Codec.fmtCmd, TestWhen.format);
    defer std.testing.allocator.free(exported);

    var table2 = KeybindingTable(TestCmd, TestWhen){};
    defer table2.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), table2.loadFromJsonc(std.testing.allocator, exported, Codec.parseCmd, TestWhen.parse));
    try std.testing.expectEqualStrings("Cmd+B", table2.formatShortcutForCommand(.build, &sc_buf).?);

    // 2-step chord dispatch & Escape cancellation
    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 800, .height = 600 };
    pctx.bindHostStores(&store, &snap);
    var uic = Context{
        .arena = std.testing.allocator,
        .canvas = undefined,
        .paint = undefined,
        .font_title = undefined,
        .font_body = undefined,
        .font_mono = undefined,
        .platform_ctx = &pctx,
        .root_rect = .{ .left = 0, .top = 0, .right = 800, .bottom = 600 },
    };
    defer uic.deinit();
    uic.pass = .input;

    const k_ev = [_]KeyEvent{.{ .key = .key_k, .cmd = true }};
    uic.key_events = &k_ev;
    const r1 = table2.pollDispatch(&uic, false, true, Codec.evalWhen);
    try std.testing.expect(r1 == .pending_chord);

    const esc_ev = [_]KeyEvent{.{ .key = .escape }};
    uic.key_events = &esc_ev;
    const r_cancel = table2.pollDispatch(&uic, false, true, Codec.evalWhen);
    try std.testing.expect(r_cancel == .chord_cancelled);

    uic.key_events = &k_ev;
    _ = table2.pollDispatch(&uic, false, true, Codec.evalWhen);
    const s_ev = [_]KeyEvent{.{ .key = .key_s, .cmd = true }};
    uic.key_events = &s_ev;
    const r2 = table2.pollDispatch(&uic, false, true, Codec.evalWhen);
    try std.testing.expectEqual(KeyDispatchResult(TestCmd){ .command = .open_keys }, r2);
}

test "KeybindingTable reserve_ctrl_for_terminal preserves Ctrl+K/Ctrl+W while keeping Cmd+K chord and F5" {
    const Cmd = enum {
        cmd_k_chord,
        kill_line_ctrl,
        close_tab_ctrl,
        f5_run,
    };
    const When = enum {
        always,
    };
    const Tbl = KeybindingTable(Cmd, When);
    const Hooks = struct {
        fn eval(_: bool, entry: Tbl.Entry) bool {
            _ = entry;
            return true;
        }
    };

    // Helper checks for macOS vs non-Apple OS terminal reservation
    try std.testing.expect(isTerminalReservedCtrlEventForOs(.{ .key = .key_k, .ctrl = true }, true));
    try std.testing.expect(isTerminalReservedCtrlEventForOs(.{ .key = .key_w, .ctrl = true }, true));
    try std.testing.expect(!isTerminalReservedCtrlEventForOs(.{ .key = .key_k, .cmd = true }, true));
    try std.testing.expect(isTerminalReservedCtrlEventForOs(.{ .key = .key_c, .ctrl = true }, false));
    try std.testing.expect(!isTerminalReservedCtrlEventForOs(.{ .key = .key_c, .ctrl = true, .shift = true }, false));

    // `.cmd = true` must NOT match `.ctrl = true` on Apple OS
    try std.testing.expect(!shortcutMatchesEvent(.{ .key = .key_k, .cmd = true }, .{ .key = .key_k, .ctrl = true }, true));
    try std.testing.expect(shortcutMatchesEvent(.{ .key = .key_k, .cmd = true }, .{ .key = .key_k, .cmd = true }, true));

    var table = Tbl{};
    defer table.deinit(std.testing.allocator);
    try table.addDefault(std.testing.allocator, .{
        .command_id = .kill_line_ctrl,
        .chord = KeyChord.single(.{ .key = .key_k, .ctrl = true }),
    });
    try table.addDefault(std.testing.allocator, .{
        .command_id = .close_tab_ctrl,
        .chord = KeyChord.single(.{ .key = .key_w, .ctrl = true }),
    });
    try table.addDefault(std.testing.allocator, .{
        .command_id = .cmd_k_chord,
        .chord = KeyChord.init(.{ .key = .key_k, .cmd = true }, .{ .key = .key_s, .cmd = true }),
    });
    try table.addDefault(std.testing.allocator, .{
        .command_id = .f5_run,
        .chord = KeyChord.single(.{ .key = .f5 }),
    });

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 800, .height = 600 };
    pctx.bindHostStores(&store, &snap);
    var uic = Context{
        .arena = std.testing.allocator,
        .canvas = undefined,
        .paint = undefined,
        .font_title = undefined,
        .font_body = undefined,
        .font_mono = undefined,
        .platform_ctx = &pctx,
        .root_rect = .{ .left = 0, .top = 0, .right = 800, .bottom = 600 },
    };
    defer uic.deinit();
    uic.pass = .input;

    // 1. When reserve_ctrl_for_terminal=true, Ctrl+K and Ctrl+W pass through (.none)
    const ctrl_k = [_]KeyEvent{.{ .key = .key_k, .ctrl = true }};
    uic.key_events = &ctrl_k;
    try std.testing.expectEqual(KeyDispatchResult(Cmd).none, table.pollDispatch(&uic, true, true, Hooks.eval));

    const ctrl_w = [_]KeyEvent{.{ .key = .key_w, .ctrl = true }};
    uic.key_events = &ctrl_w;
    try std.testing.expectEqual(KeyDispatchResult(Cmd).none, table.pollDispatch(&uic, true, true, Hooks.eval));

    // 2. When reserve_ctrl_for_terminal=false (non-terminal pane), Ctrl+K dispatches
    uic.key_events = &ctrl_k;
    try std.testing.expectEqual(KeyDispatchResult(Cmd){ .command = .kill_line_ctrl }, table.pollDispatch(&uic, false, true, Hooks.eval));

    // 3. Even when terminal has focus (reserve_ctrl_for_terminal=true), Cmd+K Cmd+S and F5 still work!
    const cmd_k = [_]KeyEvent{.{ .key = .key_k, .cmd = true }};
    uic.key_events = &cmd_k;
    try std.testing.expect(table.pollDispatch(&uic, true, true, Hooks.eval) == .pending_chord);
    const cmd_s = [_]KeyEvent{.{ .key = .key_s, .cmd = true }};
    uic.key_events = &cmd_s;
    try std.testing.expectEqual(KeyDispatchResult(Cmd){ .command = .cmd_k_chord }, table.pollDispatch(&uic, true, true, Hooks.eval));

    const f5_ev = [_]KeyEvent{.{ .key = .f5 }};
    uic.key_events = &f5_ev;
    try std.testing.expectEqual(KeyDispatchResult(Cmd){ .command = .f5_run }, table.pollDispatch(&uic, true, true, Hooks.eval));
}
