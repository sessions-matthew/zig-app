//! Background Render-Stall Watchdog, Directed Signal Stack Capture, & Crash State Bundler.
//!
//! Monitors active frame pipeline phases (`events`, `pass_input`, `pass_paint`, `next_drawable`,
//! `gpu_flush`, `metal_present`, `live_resize_tick`) from a background thread using lock-free
//! seqlock heartbeats on `PlatformContext`.
//!
//! When a render phase exceeds `panic_ms` (default 1000 ms, or 2500 ms floor for `next_drawable`)
//! while not paused for native modal dialogs or attached to a debugger (`P_TRACED`):
//!   1. Writes a zero-allocation diagnostic JSON bundle (`stall-<ts>-<pid>.json` & `latest-stall.json`)
//!      with the stalled phase/subphase, triggering `PlatformContext` inputs, UI scope/widget
//!      breadcrumbs, `TextCache` stats, rolling frame history, and latest `EditorDocument` snapshot.
//!   2. Sends directed `SIGUSR1` via `pthread_kill` to the stalled render thread so Thread 0 captures
//!      both an async-signal-safe raw `backtrace_symbols_fd` trace and a DWARF-symbolicated trace,
//!      runs `app_dump_crash_recovery` to save unsaved dirty buffers into `stall-<ts>-<pid>.recovery/`,
//!      and calls `std.process.abort()` (`SIGABRT`) so macOS CrashReporter emits an `.ips` crash log.
//!
//! Phases that exceed `warn_ms` (default 250 ms) without reaching `panic_ms` emit a non-fatal
//! `slow-frame-<ts>-<pid>.json` bundle (throttled with a 5-second cooldown).

const std = @import("std");
const builtin = @import("builtin");
const app_api = @import("app_api.zig");
const bundle = @import("bundle.zig");
const fs_util = @import("fs_util.zig");
const state_store = @import("state_store.zig");
const profiler = @import("profiler.zig");
const objc = @import("macos/objc.zig");

const PlatformContext = app_api.PlatformContext;
const WatchdogPhase = app_api.WatchdogPhase;
const CrashBreadcrumbs = app_api.CrashBreadcrumbs;
const SnapshotBuffer = state_store.SnapshotBuffer;
const FrameMetricsCollector = profiler.FrameMetricsCollector;
const FrameSample = profiler.FrameSample;

const is_macos = (builtin.os.tag == .macos);
const is_ios = (builtin.os.tag == .ios);
const is_windows = (builtin.os.tag == .windows);
const is_wasm = builtin.cpu.arch.isWasm();
const is_android = (builtin.os.tag == .linux) and (builtin.abi == .android or builtin.abi == .androideabi);
const is_linux = (builtin.os.tag == .linux) and !is_android;
const use_posix_signal = (!is_windows and !is_ios and !is_wasm);
const use_backtrace_symbols = (!is_windows and !is_ios and !is_android and !is_wasm);

pub const DefaultPanicMs: u32 = 1000;
pub const DefaultWarnMs: u32 = 250;
pub const DrawablePanicFloorMs: u32 = 2500;
pub const SlowDumpCooldownNs: u64 = 5_000_000_000;

extern "c" fn time(tloc: ?*i64) i64;

const darwin_c = if (is_macos or is_ios) struct {
    extern "c" fn sysctl(
        name: [*]c_int,
        namelen: c_uint,
        oldp: ?*anyopaque,
        oldlenp: *usize,
        newp: ?*const anyopaque,
        newlen: usize,
    ) c_int;
} else struct {};

const bt_c = if (use_backtrace_symbols) struct {
    extern "c" fn backtrace(buffer: [*]?*anyopaque, size: c_int) c_int;
    extern "c" fn backtrace_symbols_fd(buffer: [*]const ?*anyopaque, size: c_int, fd: c_int) void;
} else struct {};

const win32_c = if (is_windows) struct {
    extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
    extern "kernel32" fn IsDebuggerPresent() callconv(.winapi) c_int;
} else struct {};

pub const InitOptions = struct {
    panic_ms: ?u32 = null,
    warn_ms: ?u32 = null,
    crash_dir: ?[]const u8 = null,
    abort_on_panic: bool = true,
};

pub const DumpKind = enum {
    render_stall_panic,
    slow_frame_warning,
    manual_dump,

    pub fn asString(self: DumpKind) []const u8 {
        return switch (self) {
            .render_stall_panic => "render_stall_panic",
            .slow_frame_warning => "slow_frame_warning",
            .manual_dump => "manual_dump",
        };
    }
};

// Module-level atomic state shared with `hostWatchdogCtlImpl`, modal pauses, and the `SIGUSR1` handler.
var g_active_watchdog: std.atomic.Value(?*RenderWatchdog) = .init(null);
var g_modal_pause_depth: std.atomic.Value(u32) = .init(0);
var g_modal_pause_start_ns: std.atomic.Value(u64) = .init(0);

var g_signal_trace_fd: std.atomic.Value(c_int) = .init(-1);
var g_signal_should_abort: std.atomic.Value(bool) = .init(true);
var g_signal_completed: std.atomic.Value(bool) = .init(false);
var g_signal_ctx: std.atomic.Value(?*PlatformContext) = .init(null);
var g_signal_recovery_fn: std.atomic.Value(?app_api.AppDumpCrashRecoveryFn) = .init(null);
var g_signal_rec_dir_buf: [512]u8 = @splat(0);
var g_signal_rec_dir_len: std.atomic.Value(usize) = .init(0);

/// Pauses stall detection across nested blocking OS dialogs or AppKit tracking loops
/// (e.g. `NSOpenPanel`, `NSSavePanel`, `performWindowDragWithEvent:`).
pub fn pauseModalGlobal() void {
    if (g_modal_pause_depth.fetchAdd(1, .acq_rel) == 0) {
        g_modal_pause_start_ns.store(objc.getMonotonicNs(), .release);
    }
}

/// Resumes stall detection after a blocking OS dialog/drag completes, refreshing the active
/// context's phase start timestamp before dropping `g_modal_pause_depth` to zero.
pub fn resumeModalGlobal() void {
    while (true) {
        const cur = g_modal_pause_depth.load(.acquire);
        if (cur == 0) return;
        if (cur == 1) {
            if (g_active_watchdog.load(.acquire)) |wd| {
                if (wd.active_ctx.load(.acquire)) |ctx| {
                    const now_ns = objc.getMonotonicNs();
                    const paused_delta = now_ns -| g_modal_pause_start_ns.load(.acquire);
                    if (@atomicLoad(u32, &ctx.watchdog_pause_depth, .acquire) == 0) {
                        ctx.watchdog_paused_ns +%= paused_delta;
                        if (ctx.breadcrumbs.subphase_enter_ns != 0) {
                            ctx.breadcrumbs.subphase_enter_ns = now_ns;
                        }
                    }
                    ctx.watchdog_phase_start_ns = now_ns;
                    @atomicStore(u32, &ctx.watchdog_start_ms, @truncate(now_ns / 1_000_000), .release);
                    _ = @atomicRmw(u32, &ctx.watchdog_heartbeat_seq, .Add, 1, .acq_rel);
                }
            }
        }
        if (g_modal_pause_depth.cmpxchgWeak(cur, cur - 1, .acq_rel, .monotonic) == null) {
            return;
        }
    }
}

/// Zero-allocation `std.Io.Writer` backed by a caller-supplied stack buffer and raw POSIX/Win32 `fd`.
pub const FdWriter = struct {
    fd: c_int,
    interface: std.Io.Writer,

    pub fn init(fd: c_int, buf: []u8) FdWriter {
        return .{
            .fd = fd,
            .interface = .{
                .buffer = buf,
                .vtable = &.{
                    .drain = drain,
                },
            },
        };
    }

    pub fn terminal(self: *FdWriter) std.Io.Terminal {
        return .{
            .writer = &self.interface,
            .mode = .no_color,
        };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *FdWriter = @fieldParentPtr("interface", w);
        const buffered = w.buffered();
        if (buffered.len > 0) {
            if (!fs_util.writeAllRaw(self.fd, buffered)) return error.WriteFailed;
            w.end = 0;
        }
        var total: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            if (slice.len > 0) {
                if (!fs_util.writeAllRaw(self.fd, slice)) return error.WriteFailed;
                total += slice.len;
            }
        }
        const pattern = data[data.len - 1];
        if (pattern.len > 0) {
            for (0..splat) |_| {
                if (!fs_util.writeAllRaw(self.fd, pattern)) return error.WriteFailed;
                total += pattern.len;
            }
        }
        return total;
    }
};

fn sleepMs(ms: u32) void {
    if (comptime is_wasm) return;
    if (ms == 0) return;
    if (comptime is_windows) {
        win32_c.Sleep(ms);
    } else {
        const ts = std.c.timespec{
            .sec = @intCast(ms / 1000),
            .nsec = @as(isize, @intCast(ms % 1000)) * 1_000_000,
        };
        _ = std.c.nanosleep(&ts, null);
    }
}

fn parseEnvU32(name: [*:0]const u8) ?u32 {
    const raw_z = fs_util.getenv(name) orelse return null;
    const raw = std.mem.trim(u8, std.mem.sliceTo(raw_z, 0), " \t\r\n");
    if (raw.len == 0) return null;
    return std.fmt.parseInt(u32, raw, 10) catch null;
}

fn safeFloat(v: f32) f32 {
    return if (std.math.isFinite(v)) v else 0.0;
}

fn currentPid() i64 {
    if (comptime (is_windows or is_wasm)) return 0;
    return @intCast(std.c.getpid());
}

fn currentUnixSec() i64 {
    const t = time(null);
    return if (t >= 0) t else 0;
}

pub fn resolveMobileCrashDirFromDocuments(docs_root: []const u8, out_buf: *[512]u8) usize {
    const clean_docs = std.mem.trimEnd(u8, docs_root, "/\\");
    if (clean_docs.len == 0 or clean_docs.len + 16 >= out_buf.len) return 0;

    var docs_z: [512:0]u8 = @splat(0);
    @memcpy(docs_z[0..clean_docs.len], clean_docs);
    docs_z[clean_docs.len] = 0;
    _ = fs_util.mkdir(&docs_z, 0o755);

    var dir_z: [512:0]u8 = @splat(0);
    const p = std.fmt.bufPrint(dir_z[0 .. dir_z.len - 1], "{s}/crashes", .{clean_docs}) catch return 0;
    dir_z[p.len] = 0;
    _ = fs_util.mkdir(&dir_z, 0o755);
    if (fs_util.isDirectoryOnDisk(&dir_z)) {
        @memcpy(out_buf[0..p.len], p);
        out_buf[p.len] = 0;
        return p.len;
    }
    return 0;
}

fn ensureCrashDirPath(override_opt: ?[]const u8, out_buf: *[512]u8) usize {
    const env_dir: ?[]const u8 = if (override_opt) |o|
        (if (o.len > 0) o else null)
    else if (fs_util.getenv("LIGHTNING_CRASH_DIR")) |z| blk: {
        const s = std.mem.trim(u8, std.mem.sliceTo(z, 0), " \t\r\n");
        break :blk if (s.len > 0) s else null;
    } else null;

    if (env_dir) |dir_slice| {
        const clean = std.mem.trimEnd(u8, dir_slice, "/\\");
        if (clean.len > 0 and clean.len < out_buf.len - 1) {
            if (clean[0] == '/') {
                _ = fs_util.mkdirRecursiveInDir("/", std.mem.trimStart(u8, clean, "/"));
            } else {
                _ = fs_util.mkdirRecursiveInDir(".", clean);
            }
            @memcpy(out_buf[0..clean.len], clean);
            out_buf[clean.len] = 0;
            return clean.len;
        }
    }

    if (comptime (is_ios or is_android)) {
        const mobile_len = resolveMobileCrashDirFromDocuments(bundle.getDocumentsRoot(), out_buf);
        if (mobile_len > 0) return mobile_len;
    }

    if (fs_util.getenv("HOME")) |home_z| {
        const home = std.mem.trimEnd(u8, std.mem.sliceTo(home_z, 0), "/\\");
        if (home.len > 0 and home.len + 24 < out_buf.len) {
            var base_z: [512:0]u8 = @splat(0);
            if (std.fmt.bufPrint(base_z[0 .. base_z.len - 1], "{s}/.lightning", .{home})) |p1| {
                base_z[p1.len] = 0;
                _ = fs_util.mkdir(&base_z, 0o755);
            } else |_| {}
            if (std.fmt.bufPrint(out_buf[0 .. out_buf.len - 1], "{s}/.lightning/crashes", .{home})) |p2| {
                var dir_z: [512:0]u8 = @splat(0);
                @memcpy(dir_z[0..p2.len], p2);
                _ = fs_util.mkdir(&dir_z, 0o755);
                if (fs_util.isDirectoryOnDisk(&dir_z)) {
                    out_buf[p2.len] = 0;
                    return p2.len;
                }
            } else |_| {}
        }
    }

    const tmp_root = std.mem.trimEnd(u8, fs_util.tempDirPath(), "/\\");
    if (std.fmt.bufPrint(out_buf[0 .. out_buf.len - 1], "{s}/lightning-crashes", .{tmp_root})) |p3| {
        var dir_z: [512:0]u8 = @splat(0);
        @memcpy(dir_z[0..p3.len], p3);
        _ = fs_util.mkdir(&dir_z, 0o755);
        out_buf[p3.len] = 0;
        return p3.len;
    } else |_| {}
    return 0;
}

/// Returns `true` when the process is actively attached to a debugger (e.g. LLDB/GDB).
pub fn isDebuggerAttached() bool {
    if (comptime (is_macos or is_ios)) {
        // CTL_KERN (1), KERN_PROC (14), KERN_PROC_PID (1), pid
        var mib = [4]c_int{ 1, 14, 1, std.c.getpid() };
        var proc_buf: [1024]u8 align(8) = @splat(0);
        var len: usize = proc_buf.len;
        if (darwin_c.sysctl(&mib, 4, &proc_buf, &len, null, 0) != 0) return false;
        const p_flag_offset = 4 * @sizeOf(usize); // kp_proc.p_flag in struct extern_proc (32 on 64-bit Darwin)
        if (len < p_flag_offset + @sizeOf(c_int)) return false;
        const p_flag = std.mem.readInt(c_int, proc_buf[p_flag_offset..][0..@sizeOf(c_int)], .little);
        const P_TRACED: c_int = 0x00000800;
        return (p_flag & P_TRACED) != 0;
    } else if (comptime is_linux) {
        const fp = std.c.fopen("/proc/self/status", "rb") orelse return false;
        defer _ = std.c.fclose(fp);
        var buf: [2048]u8 = undefined;
        const n = std.c.fread(&buf, 1, buf.len, fp);
        if (n == 0) return false;
        const slice = buf[0..n];
        const needle = "TracerPid:";
        const idx = std.mem.indexOf(u8, slice, needle) orelse return false;
        var pos = idx + needle.len;
        while (pos < slice.len and (slice[pos] == ' ' or slice[pos] == '\t')) : (pos += 1) {}
        if (pos >= slice.len) return false;
        return slice[pos] != '0';
    } else if (comptime is_windows) {
        return win32_c.IsDebuggerPresent() != 0;
    } else {
        return false;
    }
}

/// Returns the effective panic budget in milliseconds for `phase`.
pub fn effectivePanicBudgetMs(phase: WatchdogPhase, base_panic_ms: u32) u32 {
    if (base_panic_ms == 0) return 0;
    if (phase == .next_drawable) {
        return @max(base_panic_ms, DrawablePanicFloorMs);
    }
    return base_panic_ms;
}

/// Serializes a complete diagnostic crash/slow-frame/manual JSON bundle with zero heap allocations.
pub fn writeDiagnosticBundleJson(
    path_z: [*:0]const u8,
    kind: DumpKind,
    phase: WatchdogPhase,
    elapsed_ms: u64,
    threshold_ms: u32,
    trace_file: ?[]const u8,
    recovery_dir: ?[]const u8,
    ctx: *const PlatformContext,
    snap_opt: ?*SnapshotBuffer,
    metrics_opt: ?*const FrameMetricsCollector,
) bool {
    const fd = fs_util.openWriteTruncRaw(path_z);
    if (fd < 0) return false;
    defer fs_util.closeRaw(fd);

    var write_buf: [1024]u8 = undefined;
    var fw = FdWriter.init(fd, &write_buf);
    var jw: std.json.Stringify = .{
        .writer = &fw.interface,
        .options = .{ .whitespace = .indent_2 },
    };

    writeBundleJsonToStringify(&jw, kind, phase, elapsed_ms, threshold_ms, trace_file, recovery_dir, ctx, snap_opt, metrics_opt) catch return false;
    fw.interface.writeByte('\n') catch return false;
    fw.interface.flush() catch return false;
    _ = fs_util.fsync(fd);
    return true;
}

fn writeBundleJsonToStringify(
    jw: *std.json.Stringify,
    kind: DumpKind,
    phase: WatchdogPhase,
    elapsed_ms: u64,
    threshold_ms: u32,
    trace_file: ?[]const u8,
    recovery_dir: ?[]const u8,
    ctx: *const PlatformContext,
    snap_opt: ?*SnapshotBuffer,
    metrics_opt: ?*const FrameMetricsCollector,
) !void {
    const bc = &ctx.breadcrumbs;
    const raw_sub = bc.subphase();
    const sub = if (raw_sub.len > 0) raw_sub else bc.slowestSubphase();
    const ui_pass_str: []const u8 = switch (bc.ui_pass) {
        1 => "input",
        2 => "paint",
        else => "none",
    };

    try jw.beginObject();
    try jw.objectField("kind");
    try jw.write(kind.asString());
    try jw.objectField("pid");
    try jw.write(currentPid());
    try jw.objectField("timestamp_unix");
    try jw.write(currentUnixSec());
    try jw.objectField("phase");
    try jw.write(phase.name());
    try jw.objectField("subphase");
    try jw.write(sub);
    try jw.objectField("elapsed_ms");
    try jw.write(elapsed_ms);
    try jw.objectField("threshold_ms");
    try jw.write(threshold_ms);
    try jw.objectField("trace_file");
    try jw.write(trace_file);
    try jw.objectField("recovery_dir");
    try jw.write(recovery_dir);

    try jw.objectField("window");
    try jw.beginObject();
    try jw.objectField("window_id");
    try jw.write(ctx.window_id);
    try jw.objectField("width");
    try jw.write(safeFloat(ctx.width));
    try jw.objectField("height");
    try jw.write(safeFloat(ctx.height));
    try jw.objectField("dpi_scale");
    try jw.write(safeFloat(ctx.dpi_scale));
    try jw.objectField("is_fullscreen");
    try jw.write(ctx.is_fullscreen);
    try jw.objectField("frame_count");
    try jw.write(ctx.frame_count);
    try jw.objectField("reload_count");
    try jw.write(ctx.reload_count);
    try jw.objectField("active_workspace");
    try jw.write(ctx.activeWorkspace());
    try jw.objectField("needs_continuous_redraw");
    try jw.write(ctx.needs_continuous_redraw);
    try jw.objectField("force_full_redraw");
    try jw.write(ctx.force_full_redraw);
    try jw.objectField("last_dirty_rect");
    try jw.beginObject();
    try jw.objectField("left");
    try jw.write(safeFloat(ctx.last_dirty_rect.left));
    try jw.objectField("top");
    try jw.write(safeFloat(ctx.last_dirty_rect.top));
    try jw.objectField("right");
    try jw.write(safeFloat(ctx.last_dirty_rect.right));
    try jw.objectField("bottom");
    try jw.write(safeFloat(ctx.last_dirty_rect.bottom));
    try jw.endObject();
    try jw.endObject();

    try jw.objectField("trigger_input");
    try jw.beginObject();
    try jw.objectField("mouse_x");
    try jw.write(safeFloat(ctx.mouse_x));
    try jw.objectField("mouse_y");
    try jw.write(safeFloat(ctx.mouse_y));
    try jw.objectField("mouse_down");
    try jw.write(ctx.mouse_down);
    try jw.objectField("mouse_pressed");
    try jw.write(ctx.mouse_pressed);
    try jw.objectField("mouse_released");
    try jw.write(ctx.mouse_released);
    try jw.objectField("right_mouse_down");
    try jw.write(ctx.right_mouse_down);
    try jw.objectField("right_mouse_pressed");
    try jw.write(ctx.right_mouse_pressed);
    try jw.objectField("mouse_click_count");
    try jw.write(ctx.mouse_click_count);
    try jw.objectField("scroll_dx");
    try jw.write(safeFloat(ctx.scroll_dx));
    try jw.objectField("scroll_dy");
    try jw.write(safeFloat(ctx.scroll_dy));
    try jw.objectField("magnify_delta");
    try jw.write(safeFloat(ctx.magnify_delta));
    try jw.objectField("key_events");
    try jw.beginArray();
    for (ctx.keyEvents()) |ev| {
        try jw.beginObject();
        try jw.objectField("key");
        try jw.write(@tagName(ev.key));
        try jw.objectField("cmd");
        try jw.write(ev.cmd);
        try jw.objectField("shift");
        try jw.write(ev.shift);
        try jw.objectField("alt");
        try jw.write(ev.alt);
        try jw.objectField("ctrl");
        try jw.write(ev.ctrl);
        try jw.endObject();
    }
    try jw.endArray();
    try jw.objectField("text_input");
    try jw.write(ctx.textInput());
    try jw.endObject();

    try jw.objectField("breadcrumbs");
    try jw.beginObject();
    try jw.objectField("slowest_subphase");
    try jw.write(bc.slowestSubphase());
    try jw.objectField("slowest_subphase_us");
    try jw.write(bc.slowest_subphase_us);
    try jw.objectField("ui_pass");
    try jw.write(ui_pass_str);
    try jw.objectField("ui_scope");
    try jw.write(bc.uiScope());
    try jw.objectField("ui_last_widget");
    try jw.write(bc.uiLastWidget());
    try jw.objectField("ui_rect_count");
    try jw.write(bc.ui_rect_count);
    try jw.objectField("ui_id_depth");
    try jw.write(bc.ui_id_depth);
    try jw.objectField("ui_top_widget_id");
    try jw.write(bc.ui_top_widget_id);
    try jw.objectField("active_file");
    try jw.write(bc.activeFile());
    try jw.objectField("active_buffer_bytes");
    try jw.write(bc.active_buffer_bytes);
    try jw.objectField("active_buffer_lines");
    try jw.write(bc.active_buffer_lines);
    try jw.objectField("active_cursor_offset");
    try jw.write(bc.active_cursor_offset);
    try jw.objectField("open_file_count");
    try jw.write(bc.open_file_count);
    try jw.objectField("dirty_buffer_count");
    try jw.write(bc.dirty_buffer_count);
    try jw.objectField("workspace_file_count");
    try jw.write(bc.workspace_file_count);
    try jw.objectField("active_pane");
    try jw.write(bc.active_pane);
    try jw.objectField("pane_count");
    try jw.write(bc.pane_count);
    try jw.objectField("active_sidebar_view");
    try jw.write(bc.active_sidebar_view);
    try jw.objectField("flags");
    try jw.beginObject();
    try jw.objectField("show_sidebar");
    try jw.write((bc.app_flags & CrashBreadcrumbs.FlagShowSidebar) != 0);
    try jw.objectField("show_bottom_panel");
    try jw.write((bc.app_flags & CrashBreadcrumbs.FlagShowBottomPanel) != 0);
    try jw.objectField("show_agent_panel");
    try jw.write((bc.app_flags & CrashBreadcrumbs.FlagShowAgentPanel) != 0);
    try jw.objectField("show_minimap");
    try jw.write((bc.app_flags & CrashBreadcrumbs.FlagShowMinimap) != 0);
    try jw.objectField("show_command_palette");
    try jw.write((bc.app_flags & CrashBreadcrumbs.FlagShowCommandPalette) != 0);
    try jw.objectField("context_menu_open");
    try jw.write((bc.app_flags & CrashBreadcrumbs.FlagContextMenuOpen) != 0);
    try jw.objectField("agy_active");
    try jw.write((bc.app_flags & CrashBreadcrumbs.FlagAgyActive) != 0);
    try jw.objectField("git_busy");
    try jw.write((bc.app_flags & CrashBreadcrumbs.FlagGitBusy) != 0);
    try jw.objectField("task_running");
    try jw.write((bc.app_flags & CrashBreadcrumbs.FlagTaskRunning) != 0);
    try jw.objectField("supercomplete_active");
    try jw.write((bc.app_flags & CrashBreadcrumbs.FlagSupercompleteActive) != 0);
    try jw.endObject();
    try jw.endObject();

    try jw.objectField("text_cache");
    try jw.beginObject();
    try jw.objectField("lookups");
    try jw.write(ctx.text_cache_lookups);
    try jw.objectField("hits");
    try jw.write(ctx.text_cache_hits);
    try jw.objectField("misses");
    try jw.write(ctx.text_cache_misses);
    try jw.objectField("evictions");
    try jw.write(ctx.text_cache_evictions);
    try jw.endObject();

    try jw.objectField("recent_frames");
    try jw.beginArray();
    if (metrics_opt) |metrics| {
        var samples_buf: [64]FrameSample = undefined;
        const count = metrics.getRecentSamplesChronological(&samples_buf);
        for (samples_buf[0..count]) |s| {
            try jw.beginObject();
            try jw.objectField("total_ms");
            try jw.write(@as(f64, @floatFromInt(s.total_ns)) / 1_000_000.0);
            try jw.objectField("events_us");
            try jw.write(@as(f64, @floatFromInt(s.events_ns)) / 1000.0);
            try jw.objectField("input_us");
            try jw.write(@as(f64, @floatFromInt(s.input_ns)) / 1000.0);
            try jw.objectField("paint_us");
            try jw.write(@as(f64, @floatFromInt(s.paint_ns)) / 1000.0);
            try jw.objectField("gpu_flush_us");
            try jw.write(@as(f64, @floatFromInt(s.gpu_flush_ns)) / 1000.0);
            try jw.objectField("metal_present_us");
            try jw.write(@as(f64, @floatFromInt(s.metal_present_ns)) / 1000.0);
            try jw.objectField("damage_pct");
            try jw.write(safeFloat(s.damage_pct));
            try jw.endObject();
        }
    }
    try jw.endArray();

    try jw.objectField("editor_document");
    var wrote_doc = false;
    if (snap_opt) |snap| {
        if (snap.tryLock()) {
            defer snap.unlock();
            const raw_json = snap.slice();
            if (raw_json.len > 0 and (raw_json[0] == '{' or raw_json[0] == '[')) {
                try jw.beginWriteRaw();
                try jw.writer.writeAll(raw_json);
                jw.endWriteRaw();
                wrote_doc = true;
            }
        }
    }
    if (!wrote_doc) {
        try jw.write(null);
    }

    try jw.endObject();
}

const handleStallSignalPosix = if (use_posix_signal) struct {
    fn handler(_: std.posix.SIG, _: *const std.posix.siginfo_t, ctx_ptr: ?*anyopaque) callconv(.c) void {
        const trace_fd = g_signal_trace_fd.load(.acquire);

        // 1. Fast async-signal-safe native backtrace (captures both host + hot-reloaded dylib symbols)
        const also_stderr = g_signal_should_abort.load(.acquire);
        if (comptime use_backtrace_symbols) {
            var addrs: [64]?*anyopaque = @splat(null);
            const n_frames = bt_c.backtrace(&addrs, addrs.len);
            if (n_frames > 0) {
                const count: usize = @intCast(n_frames);
                if (trace_fd >= 0) {
                    _ = fs_util.writeAllRaw(trace_fd, "--- backtrace_symbols_fd ---\n");
                    bt_c.backtrace_symbols_fd(&addrs, n_frames, trace_fd);
                }
                if (also_stderr) {
                    _ = fs_util.writeAllRaw(2, "--- backtrace_symbols_fd ---\n");
                    bt_c.backtrace_symbols_fd(&addrs, n_frames, 2);
                }
                _ = count;
            }
        }

        // 2. Zero-allocation dirty-buffer recovery dump (`EditorState.dumpCrashRecovery`)
        const rec_len = g_signal_rec_dir_len.load(.acquire);
        if (rec_len > 0) {
            if (g_signal_recovery_fn.load(.acquire)) |rec_fn| {
                if (g_signal_ctx.load(.acquire)) |ctx| {
                    const recovered = rec_fn(ctx, &g_signal_rec_dir_buf, rec_len);
                    var rec_msg_buf: [128]u8 = undefined;
                    if (std.fmt.bufPrint(&rec_msg_buf, "\n[watchdog] Recovered {d} dirty buffer(s) into recovery directory.\n", .{recovered})) |msg| {
                        if (trace_fd >= 0) _ = fs_util.writeAllRaw(trace_fd, msg);
                        if (also_stderr) _ = fs_util.writeAllRaw(2, msg);
                    } else |_| {}
                }
            }
        }

        // 3. DWARF-symbolicated Zig stack trace from the exact pre-signal Thread 0 register context
        if (std.debug.cpu_context.fromPosixSignalContext(ctx_ptr)) |cpu_ctx| {
            if (trace_fd >= 0) {
                var fbuf: [1024]u8 = undefined;
                var fw = FdWriter.init(trace_fd, &fbuf);
                _ = fs_util.writeAllRaw(trace_fd, "\n--- Zig DWARF stack trace ---\n");
                std.debug.writeCurrentStackTrace(.{
                    .context = &cpu_ctx,
                    .allow_unsafe_unwind = true,
                }, fw.terminal()) catch {};
                fw.interface.flush() catch {};
            }
            if (also_stderr) {
                var ebuf: [1024]u8 = undefined;
                var ew = FdWriter.init(2, &ebuf);
                _ = fs_util.writeAllRaw(2, "\n--- Zig DWARF stack trace ---\n");
                std.debug.writeCurrentStackTrace(.{
                    .context = &cpu_ctx,
                    .allow_unsafe_unwind = true,
                }, ew.terminal()) catch {};
                ew.interface.flush() catch {};
            }
        }

        if (trace_fd >= 0) {
            _ = fs_util.fsync(trace_fd);
            fs_util.closeRaw(trace_fd);
            g_signal_trace_fd.store(-1, .release);
        }

        g_signal_completed.store(true, .release);

        if (g_signal_should_abort.load(.acquire)) {
            const dfl_act = std.posix.Sigaction{
                .handler = .{ .handler = std.posix.SIG.DFL },
                .mask = std.posix.sigemptyset(),
                .flags = 0,
            };
            std.posix.sigaction(std.posix.SIG.ABRT, &dfl_act, null);
            std.process.abort();
        }
    }
}.handler else void;

pub const RenderWatchdog = struct {
    panic_ms: std.atomic.Value(u32),
    warn_ms: std.atomic.Value(u32),
    abort_on_panic: bool = true,

    crash_dir_buf: [512]u8 = @splat(0),
    crash_dir_len: usize = 0,

    active_ctx: std.atomic.Value(?*PlatformContext) = .init(null),
    active_snapshot: std.atomic.Value(?*SnapshotBuffer) = .init(null),
    active_metrics: std.atomic.Value(?*const FrameMetricsCollector) = .init(null),
    active_recovery_fn: std.atomic.Value(?app_api.AppDumpCrashRecoveryFn) = .init(null),

    last_ctx: std.atomic.Value(?*PlatformContext) = .init(null),
    last_snapshot: std.atomic.Value(?*SnapshotBuffer) = .init(null),
    last_metrics: std.atomic.Value(?*const FrameMetricsCollector) = .init(null),
    last_recovery_fn: std.atomic.Value(?app_api.AppDumpCrashRecoveryFn) = .init(null),

    monitored_thread: if (use_posix_signal) std.c.pthread_t else usize = undefined,
    thread: ?std.Thread = null,
    stop_flag: std.atomic.Value(bool) = .init(false),
    triggered_count: std.atomic.Value(u32) = .init(0),
    slow_dump_count: std.atomic.Value(u32) = .init(0),
    last_slow_dump_ns: u64 = 0,

    pub fn init(opts: InitOptions) RenderWatchdog {
        const eff_panic = opts.panic_ms orelse parseEnvU32("LIGHTNING_STALL_PANIC_MS") orelse DefaultPanicMs;
        const eff_warn = opts.warn_ms orelse parseEnvU32("LIGHTNING_STALL_WARN_MS") orelse DefaultWarnMs;

        var wd = RenderWatchdog{
            .panic_ms = std.atomic.Value(u32).init(eff_panic),
            .warn_ms = std.atomic.Value(u32).init(eff_warn),
            .abort_on_panic = opts.abort_on_panic,
        };
        wd.crash_dir_len = ensureCrashDirPath(opts.crash_dir, &wd.crash_dir_buf);
        if (comptime use_posix_signal) {
            wd.monitored_thread = std.c.pthread_self();
        } else {
            wd.monitored_thread = 0;
        }
        return wd;
    }

    pub fn crashDir(self: *const RenderWatchdog) []const u8 {
        return self.crash_dir_buf[0..@min(self.crash_dir_len, self.crash_dir_buf.len)];
    }

    pub fn bindMonitoredThread(self: *RenderWatchdog) void {
        if (comptime use_posix_signal) {
            self.monitored_thread = std.c.pthread_self();
        }
    }

    pub fn start(self: *RenderWatchdog) void {
        if (comptime is_wasm) {
            self.bindMonitoredThread();
            g_active_watchdog.store(self, .release);
            return;
        }
        self.bindMonitoredThread();
        g_active_watchdog.store(self, .release);

        if (comptime use_posix_signal) {
            const act = std.posix.Sigaction{
                .handler = .{ .sigaction = handleStallSignalPosix },
                .mask = std.posix.sigemptyset(),
                .flags = std.posix.SA.SIGINFO | std.posix.SA.RESTART,
            };
            std.posix.sigaction(std.posix.SIG.USR1, &act, null);
        }

        if (self.panic_ms.load(.acquire) == 0 and self.warn_ms.load(.acquire) == 0) {
            return;
        }
        if (self.thread != null) return;

        self.stop_flag.store(false, .release);
        if (comptime !is_wasm) {
            self.thread = std.Thread.spawn(.{}, workerLoop, .{self}) catch null;
        }
    }

    pub fn stop(self: *RenderWatchdog) void {
        if (comptime is_wasm) return;
        self.stop_flag.store(true, .release);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    pub fn deinit(self: *RenderWatchdog) void {
        self.stop();
        if (g_active_watchdog.load(.acquire) == self) {
            g_active_watchdog.store(null, .release);
        }
    }

    pub fn syncContextConfig(self: *const RenderWatchdog, ctx: *PlatformContext) void {
        ctx.watchdog_panic_ms = self.panic_ms.load(.acquire);
        ctx.watchdog_warn_ms = self.warn_ms.load(.acquire);
        ctx.watchdog_slow_dumps = self.slow_dump_count.load(.acquire);
    }

    pub fn registerWindow(
        self: *RenderWatchdog,
        ctx: *PlatformContext,
        snap: ?*SnapshotBuffer,
        metrics: ?*const FrameMetricsCollector,
        recovery_fn: ?app_api.AppDumpCrashRecoveryFn,
    ) void {
        self.syncContextConfig(ctx);
        self.last_recovery_fn.store(recovery_fn, .release);
        self.last_metrics.store(metrics, .release);
        self.last_snapshot.store(snap, .release);
        self.last_ctx.store(ctx, .release);
    }

    pub fn unregisterWindow(self: *RenderWatchdog, ctx: *PlatformContext) void {
        if (self.active_ctx.load(.acquire) == ctx) {
            self.unbindWindow(ctx);
        }
        if (self.last_ctx.load(.acquire) == ctx) {
            self.last_ctx.store(null, .release);
            self.last_snapshot.store(null, .release);
            self.last_metrics.store(null, .release);
            self.last_recovery_fn.store(null, .release);
        }
    }

    pub fn bindWindow(
        self: *RenderWatchdog,
        ctx: *PlatformContext,
        snap: ?*SnapshotBuffer,
        metrics: ?*const FrameMetricsCollector,
        recovery_fn: ?app_api.AppDumpCrashRecoveryFn,
    ) void {
        self.registerWindow(ctx, snap, metrics, recovery_fn);
        self.active_recovery_fn.store(recovery_fn, .release);
        self.active_metrics.store(metrics, .release);
        self.active_snapshot.store(snap, .release);
        self.active_ctx.store(ctx, .release);
    }

    pub fn unbindWindow(self: *RenderWatchdog, ctx: *PlatformContext) void {
        if (self.active_ctx.load(.acquire) == ctx) {
            _ = ctx.endWatchdogPhase();
            self.active_ctx.store(null, .release);
        }
    }

    /// Ends the current phase on `ctx` and emits a non-fatal slow-frame warning dump if `warn_ms`
    /// was exceeded (respecting `SlowDumpCooldownNs` and debugger attachment).
    pub fn endPhase(self: *RenderWatchdog, ctx: *PlatformContext) void {
        const raw_phase = @atomicLoad(u32, &ctx.watchdog_phase, .acquire);
        if (raw_phase == 0) return;
        const phase = WatchdogPhase.fromRaw(raw_phase);
        const elapsed_ns = ctx.endWatchdogPhase();
        const elapsed_ms = elapsed_ns / 1_000_000;
        self.maybeRecordSlowPhase(ctx, phase, elapsed_ms);
    }

    /// Inspects `ctx.phase_input_us` and `ctx.phase_paint_us` recorded by `runTwoPhaseFrame`
    /// and emits a slow-frame warning if either phase exceeded `warn_ms`.
    pub fn finishTickPhase(self: *RenderWatchdog, ctx: *PlatformContext) void {
        if (@atomicLoad(u32, &ctx.watchdog_phase, .acquire) != 0) {
            self.endPhase(ctx);
            return;
        }
        const input_ms: u64 = @as(u64, ctx.phase_input_us) / 1000;
        const paint_ms: u64 = @as(u64, ctx.phase_paint_us) / 1000;
        if (input_ms >= paint_ms) {
            self.maybeRecordSlowPhase(ctx, .pass_input, input_ms);
        } else {
            self.maybeRecordSlowPhase(ctx, .pass_paint, paint_ms);
        }
    }

    fn maybeRecordSlowPhase(self: *RenderWatchdog, ctx: *PlatformContext, phase: WatchdogPhase, elapsed_ms: u64) void {
        const warn_ms = self.warn_ms.load(.acquire);
        if (warn_ms == 0 or elapsed_ms < warn_ms) return;
        if (g_modal_pause_depth.load(.acquire) > 0 or @atomicLoad(u32, &ctx.watchdog_pause_depth, .acquire) > 0) return;

        const now_ns = objc.getMonotonicNs();
        if (self.last_slow_dump_ns != 0 and now_ns -| self.last_slow_dump_ns < SlowDumpCooldownNs) return;
        if (isDebuggerAttached()) return;

        self.last_slow_dump_ns = now_ns;
        const ts = currentUnixSec();
        const pid = currentPid();
        const dir = self.crashDir();
        if (dir.len == 0) return;

        var path_z: [640:0]u8 = @splat(0);
        const path_slice = std.fmt.bufPrint(path_z[0 .. path_z.len - 1], "{s}/slow-frame-{d}-{d}.json", .{ dir, ts, pid }) catch return;
        path_z[path_slice.len] = 0;

        var latest_z: [640:0]u8 = @splat(0);
        const latest_slice = std.fmt.bufPrint(latest_z[0 .. latest_z.len - 1], "{s}/latest-slow-frame.json", .{dir}) catch "";
        if (latest_slice.len > 0) latest_z[latest_slice.len] = 0;

        const snap = self.active_snapshot.load(.acquire) orelse self.last_snapshot.load(.acquire);
        const metrics = self.active_metrics.load(.acquire) orelse self.last_metrics.load(.acquire);
        if (writeDiagnosticBundleJson(&path_z, .slow_frame_warning, phase, elapsed_ms, warn_ms, null, null, ctx, snap, metrics)) {
            if (latest_slice.len > 0) {
                _ = writeDiagnosticBundleJson(&latest_z, .slow_frame_warning, phase, elapsed_ms, warn_ms, null, null, ctx, snap, metrics);
            }
            const count = self.slow_dump_count.fetchAdd(1, .acq_rel) + 1;
            ctx.watchdog_slow_dumps = count;
            var msg_buf: [768]u8 = undefined;
            if (std.fmt.bufPrint(
                &msg_buf,
                "[watchdog] Slow frame ({d} ms in {s}, threshold {d} ms) -> {s}\n",
                .{ elapsed_ms, phase.name(), warn_ms, path_slice },
            )) |msg| {
                _ = fs_util.writeAllRaw(2, msg);
            } else |_| {}
        }
    }

    /// Writes an on-demand state & breadcrumb JSON dump into `crashDir()`, returning path length written to `out_buf`.
    pub fn writeManualDump(self: *RenderWatchdog, out_buf: ?[*]u8, out_cap: usize) usize {
        const ctx = self.active_ctx.load(.acquire) orelse self.last_ctx.load(.acquire) orelse return 0;
        const snap = self.active_snapshot.load(.acquire) orelse self.last_snapshot.load(.acquire);
        const metrics = self.active_metrics.load(.acquire) orelse self.last_metrics.load(.acquire);
        const dir = self.crashDir();
        if (dir.len == 0) return 0;

        const ts = currentUnixSec();
        const pid = currentPid();
        var path_z: [640:0]u8 = @splat(0);
        const path_slice = std.fmt.bufPrint(path_z[0 .. path_z.len - 1], "{s}/manual-{d}-{d}.json", .{ dir, ts, pid }) catch return 0;
        path_z[path_slice.len] = 0;

        const phase = WatchdogPhase.fromRaw(@atomicLoad(u32, &ctx.watchdog_phase, .acquire));
        const elapsed_ms: u64 = if (phase == .idle) 0 else @as(u64, PlatformContext.monotonicMs() -% @atomicLoad(u32, &ctx.watchdog_start_ms, .acquire));
        if (!writeDiagnosticBundleJson(&path_z, .manual_dump, phase, elapsed_ms, self.panic_ms.load(.acquire), null, null, ctx, snap, metrics)) {
            return 0;
        }

        if (out_buf) |dst| {
            if (out_cap > 0) {
                const n = @min(path_slice.len, out_cap);
                @memcpy(dst[0..n], path_slice[0..n]);
                return n;
            }
        }
        return path_slice.len;
    }

    fn workerLoop(self: *RenderWatchdog) void {
        while (!self.stop_flag.load(.acquire)) {
            const base_panic = self.panic_ms.load(.acquire);
            const active_ctx = self.active_ctx.load(.acquire);
            const sleep_interval: u32 = if (active_ctx == null or base_panic == 0)
                50
            else
                @min(@as(u32, 25), @max(@as(u32, 5), base_panic / 4));
            sleepMs(sleep_interval);

            if (self.stop_flag.load(.acquire)) break;
            if (base_panic == 0) continue;
            if (g_modal_pause_depth.load(.acquire) > 0) continue;

            const ctx = self.active_ctx.load(.acquire) orelse continue;

            // Lock-free seqlock read of phase + start_ms + pause_depth
            const seq1 = @atomicLoad(u32, &ctx.watchdog_heartbeat_seq, .acquire);
            const phase_raw = @atomicLoad(u32, &ctx.watchdog_phase, .acquire);
            const pause1 = @atomicLoad(u32, &ctx.watchdog_pause_depth, .acquire);
            const start_ms = @atomicLoad(u32, &ctx.watchdog_start_ms, .acquire);
            const seq2 = @atomicLoad(u32, &ctx.watchdog_heartbeat_seq, .acquire);

            if (phase_raw == 0 or pause1 > 0 or seq1 != seq2) continue;
            if (g_modal_pause_depth.load(.acquire) > 0) continue;

            const now_ms = PlatformContext.monotonicMs();
            const seq3 = @atomicLoad(u32, &ctx.watchdog_heartbeat_seq, .acquire);
            const pause2 = @atomicLoad(u32, &ctx.watchdog_pause_depth, .acquire);
            if (seq3 != seq2 or pause2 > 0) continue;

            const elapsed_ms = now_ms -% start_ms;
            if (elapsed_ms > 0x7FFF_FFFF) continue; // Monotonic wrap / concurrent update guard

            const phase = WatchdogPhase.fromRaw(phase_raw);
            const budget_ms = effectivePanicBudgetMs(phase, base_panic);
            if (budget_ms == 0 or elapsed_ms < budget_ms) continue;

            if (isDebuggerAttached()) {
                // Attached to LLDB/GDB — refresh timestamp so stepping at a breakpoint does not kill the session.
                @atomicStore(u32, &ctx.watchdog_start_ms, now_ms, .release);
                continue;
            }

            self.triggerStallCapture(ctx, phase, elapsed_ms, budget_ms);
        }
    }

    fn triggerStallCapture(
        self: *RenderWatchdog,
        ctx: *PlatformContext,
        phase: WatchdogPhase,
        elapsed_ms: u32,
        budget_ms: u32,
    ) void {
        const dir = self.crashDir();
        const ts = currentUnixSec();
        const pid = currentPid();

        var json_path_z: [640:0]u8 = @splat(0);
        var latest_path_z: [640:0]u8 = @splat(0);
        var trace_path_z: [640:0]u8 = @splat(0);
        var rec_dir_z: [640:0]u8 = @splat(0);

        const json_slice = if (dir.len > 0)
            (std.fmt.bufPrint(json_path_z[0 .. json_path_z.len - 1], "{s}/stall-{d}-{d}.json", .{ dir, ts, pid }) catch "")
        else
            "";
        if (json_slice.len > 0) json_path_z[json_slice.len] = 0;

        const latest_slice = if (dir.len > 0)
            (std.fmt.bufPrint(latest_path_z[0 .. latest_path_z.len - 1], "{s}/latest-stall.json", .{dir}) catch "")
        else
            "";
        if (latest_slice.len > 0) latest_path_z[latest_slice.len] = 0;

        const trace_slice = if (dir.len > 0)
            (std.fmt.bufPrint(trace_path_z[0 .. trace_path_z.len - 1], "{s}/stall-{d}-{d}.trace.txt", .{ dir, ts, pid }) catch "")
        else
            "";
        if (trace_slice.len > 0) trace_path_z[trace_slice.len] = 0;

        const rec_slice = if (dir.len > 0)
            (std.fmt.bufPrint(rec_dir_z[0 .. rec_dir_z.len - 1], "{s}/stall-{d}-{d}.recovery", .{ dir, ts, pid }) catch "")
        else
            "";
        if (rec_slice.len > 0) {
            rec_dir_z[rec_slice.len] = 0;
            _ = fs_util.mkdir(&rec_dir_z, 0o755);
        }

        const snap = self.active_snapshot.load(.acquire) orelse self.last_snapshot.load(.acquire);
        const metrics = self.active_metrics.load(.acquire) orelse self.last_metrics.load(.acquire);
        const rec_fn = self.active_recovery_fn.load(.acquire) orelse self.last_recovery_fn.load(.acquire);

        if (json_slice.len > 0) {
            _ = writeDiagnosticBundleJson(
                &json_path_z,
                .render_stall_panic,
                phase,
                elapsed_ms,
                budget_ms,
                if (trace_slice.len > 0) trace_slice else null,
                if (rec_slice.len > 0) rec_slice else null,
                ctx,
                snap,
                metrics,
            );
        }
        if (latest_slice.len > 0) {
            _ = writeDiagnosticBundleJson(
                &latest_path_z,
                .render_stall_panic,
                phase,
                elapsed_ms,
                budget_ms,
                if (trace_slice.len > 0) trace_slice else null,
                if (rec_slice.len > 0) rec_slice else null,
                ctx,
                snap,
                metrics,
            );
        }

        const trace_fd: c_int = if (trace_slice.len > 0) fs_util.openWriteTruncRaw(&trace_path_z) else -1;
        var hdr_buf: [1024]u8 = undefined;
        if (std.fmt.bufPrint(
            &hdr_buf,
            "\n================================================================================\n" ++
                "RENDER STALL WATCHDOG TRIGGERED (PID {d})\n" ++
                "  Phase:      {s} (subphase: {s})\n" ++
                "  Elapsed:    {d} ms (budget: {d} ms)\n" ++
                "  UI Scope:   {s} (widget: {s}, pass: {d}, rects: {d})\n" ++
                "  ActiveFile: {s}\n" ++
                "  State JSON: {s}\n" ++
                "================================================================================\n",
            .{
                pid,
                phase.name(),
                ctx.breadcrumbs.subphase(),
                elapsed_ms,
                budget_ms,
                ctx.breadcrumbs.uiScope(),
                ctx.breadcrumbs.uiLastWidget(),
                ctx.breadcrumbs.ui_pass,
                ctx.breadcrumbs.ui_rect_count,
                ctx.breadcrumbs.activeFile(),
                json_slice,
            },
        )) |hdr| {
            if (trace_fd >= 0) _ = fs_util.writeAllRaw(trace_fd, hdr);
            if (self.abort_on_panic) _ = fs_util.writeAllRaw(2, hdr);
        } else |_| {}

        g_signal_completed.store(false, .release);
        g_signal_should_abort.store(self.abort_on_panic, .release);
        g_signal_ctx.store(ctx, .release);
        g_signal_recovery_fn.store(rec_fn, .release);
        if (rec_slice.len > 0 and rec_slice.len <= g_signal_rec_dir_buf.len) {
            @memcpy(g_signal_rec_dir_buf[0..rec_slice.len], rec_slice);
            g_signal_rec_dir_len.store(rec_slice.len, .release);
        } else {
            g_signal_rec_dir_len.store(0, .release);
        }
        g_signal_trace_fd.store(trace_fd, .release);

        _ = self.triggered_count.fetchAdd(1, .acq_rel);

        if (comptime use_posix_signal) {
            _ = std.c.pthread_kill(self.monitored_thread, std.c.SIG.USR1);
            if (self.abort_on_panic) {
                var i: usize = 0;
                while (i < 15) : (i += 1) {
                    sleepMs(50);
                }
                // Failsafe abort in case Thread 0 deadlocked inside DWARF unwinding
                std.process.abort();
            } else {
                var i: usize = 0;
                while (i < 40 and !g_signal_completed.load(.acquire)) : (i += 1) {
                    sleepMs(25);
                }
                @atomicStore(u32, &ctx.watchdog_phase, 0, .release);
                @atomicStore(u32, &ctx.watchdog_start_ms, PlatformContext.monotonicMs(), .release);
                _ = @atomicRmw(u32, &ctx.watchdog_heartbeat_seq, .Add, 1, .acq_rel);
            }
        } else {
            if (rec_slice.len > 0) {
                if (rec_fn) |rf| {
                    _ = rf(ctx, rec_slice.ptr, rec_slice.len);
                }
            }
            if (trace_fd >= 0) {
                _ = fs_util.fsync(trace_fd);
                fs_util.closeRaw(trace_fd);
                g_signal_trace_fd.store(-1, .release);
            }
            if (self.abort_on_panic and comptime !is_wasm) {
                std.process.abort();
            } else {
                @atomicStore(u32, &ctx.watchdog_phase, 0, .release);
                @atomicStore(u32, &ctx.watchdog_start_ms, PlatformContext.monotonicMs(), .release);
                _ = @atomicRmw(u32, &ctx.watchdog_heartbeat_seq, .Add, 1, .acq_rel);
            }
        }
    }
};

/// C-ABI host control hook (`PlatformContext.host_watchdog_ctl`) used by `LiveDebugServer`
/// and plugins to inspect crash directories, tune thresholds, and trigger manual state dumps.
pub fn hostWatchdogCtlImpl(
    action: u32,
    panic_ms: u32,
    warn_ms: u32,
    out_ptr: ?[*]u8,
    out_cap: usize,
) callconv(.c) usize {
    const wd = g_active_watchdog.load(.acquire) orelse return 0;
    switch (action) {
        PlatformContext.WatchdogCtlQueryCrashDir => {
            const dir = wd.crashDir();
            if (out_ptr) |dst| {
                if (out_cap > 0) {
                    const n = @min(dir.len, out_cap);
                    @memcpy(dst[0..n], dir[0..n]);
                    return n;
                }
            }
            return dir.len;
        },
        PlatformContext.WatchdogCtlUpdateConfig => {
            wd.panic_ms.store(panic_ms, .release);
            wd.warn_ms.store(warn_ms, .release);
            if (wd.active_ctx.load(.acquire)) |ctx| wd.syncContextConfig(ctx);
            if (wd.last_ctx.load(.acquire)) |ctx| wd.syncContextConfig(ctx);
            return 1;
        },
        PlatformContext.WatchdogCtlManualDump => {
            return wd.writeManualDump(out_ptr, out_cap);
        },
        else => return 0,
    }
}

// ============================================================================
// Unit Tests
// ============================================================================

test "watchdog: default thresholds and next_drawable floor" {
    const wd = RenderWatchdog.init(.{});
    try std.testing.expectEqual(@as(u32, 1000), wd.panic_ms.load(.acquire));
    try std.testing.expectEqual(@as(u32, 250), wd.warn_ms.load(.acquire));

    try std.testing.expectEqual(@as(u32, 1000), effectivePanicBudgetMs(.pass_input, 1000));
    try std.testing.expectEqual(@as(u32, 1000), effectivePanicBudgetMs(.pass_paint, 1000));
    try std.testing.expectEqual(@as(u32, 2500), effectivePanicBudgetMs(.next_drawable, 1000));
    try std.testing.expectEqual(@as(u32, 4000), effectivePanicBudgetMs(.next_drawable, 4000));
    try std.testing.expectEqual(@as(u32, 0), effectivePanicBudgetMs(.next_drawable, 0));
}

test "watchdog: modal pause prevents false stall triggers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tmp_buf: [512]u8 = undefined;
    const tmp_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &tmp_buf);
    const tmp_dir = tmp_buf[0..tmp_len];

    var store = state_store.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var metrics = FrameMetricsCollector.init(std.testing.allocator);
    defer metrics.deinit();

    var pctx = PlatformContext{ .width = 800, .height = 600 };
    pctx.bindHostStores(&store, &snap);

    var wd = RenderWatchdog.init(.{
        .panic_ms = 40,
        .warn_ms = 0,
        .crash_dir = tmp_dir,
        .abort_on_panic = false,
    });
    wd.start();
    defer wd.deinit();

    wd.bindWindow(&pctx, &snap, &metrics, null);
    pctx.beginWatchdogPhase(.pass_input);
    pctx.pauseWatchdog();
    pauseModalGlobal();
    sleepMs(90);
    resumeModalGlobal();
    pctx.resumeWatchdog();
    wd.endPhase(&pctx);
    wd.unbindWindow(&pctx);

    try std.testing.expectEqual(@as(u32, 0), wd.triggered_count.load(.acquire));
}

test "watchdog: end-to-end mid-stall SIGUSR1 signal capture, JSON bundle, trace, and buffer recovery" {
    if (comptime !use_posix_signal) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tmp_buf: [512]u8 = undefined;
    const tmp_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &tmp_buf);
    const tmp_dir = tmp_buf[0..tmp_len];

    const Helper = struct {
        const Shared = struct {
            wd: *RenderWatchdog,
            pctx: *PlatformContext,
            snap: *SnapshotBuffer,
            metrics: *FrameMetricsCollector,
            release: std.atomic.Value(bool) = .init(false),
            saw_signal_recovery: std.atomic.Value(bool) = .init(false),
        };

        fn mockRecovery(ctx: *PlatformContext, dir_ptr: [*]const u8, dir_len: usize) callconv(.c) usize {
            _ = ctx;
            var path_z: [512:0]u8 = @splat(0);
            const rec_dir = dir_ptr[0..dir_len];
            const path = std.fmt.bufPrint(path_z[0 .. path_z.len - 1], "{s}/__recovered_test__.zig", .{rec_dir}) catch return 0;
            path_z[path.len] = 0;
            return if (fs_util.writeRawFileZ(&path_z, "pub fn recovered() void {}\n")) 1 else 0;
        }

        noinline fn stalledRenderWork(shared: *Shared) void {
            shared.wd.bindMonitoredThread();
            shared.wd.bindWindow(shared.pctx, shared.snap, shared.metrics, &mockRecovery);
            defer shared.wd.unbindWindow(shared.pctx);

            shared.pctx.beginWatchdogPhase(.pass_input);
            shared.pctx.setWatchdogSubphase("view:editor_pane");
            shared.pctx.pushScope("workbench");
            shared.pctx.pushScope("code_editor");
            shared.pctx.recordUiWidget(0xCAFE, "EditorBuffer##main", 2);
            shared.pctx.breadcrumbs.ui_pass = 1;
            shared.pctx.breadcrumbs.ui_rect_count = 42;

            while (shared.wd.triggered_count.load(.acquire) == 0 and !shared.release.load(.acquire)) {
                sleepMs(5);
            }
            // Wait briefly for SIGUSR1 delivery/completion
            var spins: usize = 0;
            while (spins < 50 and !g_signal_completed.load(.acquire)) : (spins += 1) {
                sleepMs(5);
            }
            shared.saw_signal_recovery.store(g_signal_completed.load(.acquire), .release);
            shared.pctx.popScope();
            shared.pctx.popScope();
            _ = shared.pctx.endWatchdogPhase();
        }
    };

    var store = state_store.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    snap.write("{\"show_sidebar\":true,\"active_sidebar_view\":1}");

    var metrics = FrameMetricsCollector.init(std.testing.allocator);
    defer metrics.deinit();

    var pctx = PlatformContext{
        .window_id = 7,
        .width = 1440,
        .height = 900,
        .dpi_scale = 2.0,
        .frame_count = 123,
        .mouse_x = 312.5,
        .mouse_y = 204.0,
        .mouse_pressed = true,
        .scroll_dy = -18.0,
        .text_cache_lookups = 500,
        .text_cache_hits = 490,
        .text_cache_misses = 10,
        .text_cache_evictions = 2,
    };
    pctx.bindHostStores(&store, &snap);
    pctx.setActiveWorkspace("/tmp/test_ws");
    pctx.pushKeyEvent(.{ .key = .key_p, .cmd = true });
    pctx.pushTextInput("abc");
    pctx.setBreadcrumbActiveFile("src/app/state.zig");
    pctx.breadcrumbs.active_buffer_bytes = 2048;
    pctx.breadcrumbs.active_buffer_lines = 64;
    pctx.breadcrumbs.dirty_buffer_count = 1;
    pctx.breadcrumbs.app_flags = CrashBreadcrumbs.FlagShowSidebar | CrashBreadcrumbs.FlagShowMinimap;

    metrics.recordFrame(.{
        .total_ns = 4_200_000,
        .events_ns = 100_000,
        .input_ns = 1_100_000,
        .paint_ns = 2_000_000,
        .gpu_flush_ns = 700_000,
        .metal_present_ns = 300_000,
        .damage_pct = 12.5,
    }, 8 * 1024 * 1024, 14, &pctx);

    var wd = RenderWatchdog.init(.{
        .panic_ms = 40,
        .warn_ms = 10,
        .crash_dir = tmp_dir,
        .abort_on_panic = false,
    });
    wd.start();
    defer wd.deinit();

    var shared = Helper.Shared{
        .wd = &wd,
        .pctx = &pctx,
        .snap = &snap,
        .metrics = &metrics,
    };
    const render_thread = try std.Thread.spawn(.{}, Helper.stalledRenderWork, .{&shared});
    render_thread.join();

    try std.testing.expect(wd.triggered_count.load(.acquire) >= 1);
    try std.testing.expect(shared.saw_signal_recovery.load(.acquire));

    // Verify `latest-stall.json`, `.trace.txt`, and `.recovery/__recovered_test__.zig`
    var latest_z: [512:0]u8 = @splat(0);
    const latest_path = try std.fmt.bufPrint(latest_z[0 .. latest_z.len - 1], "{s}/latest-stall.json", .{tmp_dir});
    latest_z[latest_path.len] = 0;
    const fp = std.c.fopen(&latest_z, "rb") orelse return error.MissingCrashJson;
    var json_buf: [16384]u8 = undefined;
    const json_len = std.c.fread(&json_buf, 1, json_buf.len, fp);
    _ = std.c.fclose(fp);
    try std.testing.expect(json_len > 0);

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json_buf[0..json_len], .{});
    defer parsed.deinit();
    const root_obj = parsed.value.object;
    try std.testing.expectEqualStrings("render_stall_panic", root_obj.get("kind").?.string);
    try std.testing.expectEqualStrings("pass_input", root_obj.get("phase").?.string);
    try std.testing.expectEqualStrings("view:editor_pane", root_obj.get("subphase").?.string);

    const win_obj = root_obj.get("window").?.object;
    try std.testing.expectEqual(@as(i64, 7), win_obj.get("window_id").?.integer);
    try std.testing.expectEqualStrings("/tmp/test_ws", win_obj.get("active_workspace").?.string);

    const trig_obj = root_obj.get("trigger_input").?.object;
    try std.testing.expectEqualStrings("abc", trig_obj.get("text_input").?.string);
    try std.testing.expectEqualStrings("key_p", trig_obj.get("key_events").?.array.items[0].object.get("key").?.string);

    const bc_obj = root_obj.get("breadcrumbs").?.object;
    try std.testing.expectEqualStrings("workbench/code_editor", bc_obj.get("ui_scope").?.string);
    try std.testing.expectEqualStrings("EditorBuffer##main", bc_obj.get("ui_last_widget").?.string);
    try std.testing.expectEqualStrings("src/app/state.zig", bc_obj.get("active_file").?.string);
    try std.testing.expect(bc_obj.get("flags").?.object.get("show_sidebar").?.bool);

    try std.testing.expectEqual(@as(usize, 1), root_obj.get("recent_frames").?.array.items.len);
    try std.testing.expect(root_obj.get("editor_document").?.object.get("show_sidebar").?.bool);

    // Trace file exists and is non-empty
    const trace_path = root_obj.get("trace_file").?.string;
    var trace_z: [640:0]u8 = @splat(0);
    @memcpy(trace_z[0..trace_path.len], trace_path);
    const trace_sz = fs_util.regularFileSizeOnDisk(&trace_z) orelse return error.MissingTraceFile;
    try std.testing.expect(trace_sz > 64);

    // Recovery file exists and matches mock buffer content
    const rec_dir = root_obj.get("recovery_dir").?.string;
    var rec_file_z: [640:0]u8 = @splat(0);
    const rec_file = try std.fmt.bufPrint(rec_file_z[0 .. rec_file_z.len - 1], "{s}/__recovered_test__.zig", .{rec_dir});
    rec_file_z[rec_file.len] = 0;
    try std.testing.expect(fs_util.regularFileSizeOnDisk(&rec_file_z).? > 0);
}

test "watchdog: slowestSubphase preserved across endWatchdogPhase and emitted in slow-frame JSON" {
    if (isDebuggerAttached()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tmp_buf: [512]u8 = undefined;
    const tmp_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &tmp_buf);
    const tmp_dir = tmp_buf[0..tmp_len];

    var store = state_store.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var metrics = FrameMetricsCollector.init(std.testing.allocator);
    defer metrics.deinit();

    var pctx = PlatformContext{ .width = 1024, .height = 768 };
    pctx.bindHostStores(&store, &snap);

    var wd = RenderWatchdog.init(.{
        .panic_ms = 5000,
        .warn_ms = 1,
        .crash_dir = tmp_dir,
        .abort_on_panic = false,
    });

    pctx.resetFrameSubphaseStats();
    pctx.beginWatchdogPhase(.pass_input);
    pctx.setWatchdogSubphase("poll:git");
    sleepMs(1);
    pctx.setWatchdogSubphase("poll:fs_watch");
    sleepMs(15);
    pctx.setWatchdogSubphase("view:titlebar");
    sleepMs(1);
    const elapsed_ns = pctx.endWatchdogPhase();
    try std.testing.expectEqualStrings("", pctx.breadcrumbs.subphase());
    try std.testing.expectEqualStrings("poll:fs_watch", pctx.breadcrumbs.slowestSubphase());
    try std.testing.expect(pctx.breadcrumbs.slowest_subphase_us >= 10_000);

    // Pause accounting: modal pause increments watchdog_paused_ns without polluting subphase
    const paused_before = pctx.watchdog_paused_ns;
    pctx.pauseWatchdog();
    sleepMs(8);
    pctx.resumeWatchdog();
    try std.testing.expect(pctx.watchdog_paused_ns > paused_before);

    pctx.phase_input_us = @intCast(elapsed_ns / 1000);
    wd.active_metrics.store(&metrics, .release);
    wd.active_snapshot.store(&snap, .release);
    wd.maybeRecordSlowPhase(&pctx, .pass_input, @max(@as(u64, 15), elapsed_ns / 1_000_000));

    var latest_z: [512:0]u8 = @splat(0);
    const latest_path = try std.fmt.bufPrint(latest_z[0 .. latest_z.len - 1], "{s}/latest-slow-frame.json", .{tmp_dir});
    latest_z[latest_path.len] = 0;
    const fp = std.c.fopen(&latest_z, "rb") orelse return error.MissingSlowFrameJson;
    var json_buf: [16384]u8 = undefined;
    const json_len = std.c.fread(&json_buf, 1, json_buf.len, fp);
    _ = std.c.fclose(fp);
    try std.testing.expect(json_len > 0);

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json_buf[0..json_len], .{});
    defer parsed.deinit();
    const root_obj = parsed.value.object;
    try std.testing.expectEqualStrings("poll:fs_watch", root_obj.get("subphase").?.string);
    const bc_obj = root_obj.get("breadcrumbs").?.object;
    try std.testing.expectEqualStrings("poll:fs_watch", bc_obj.get("slowest_subphase").?.string);
    try std.testing.expect(bc_obj.get("slowest_subphase_us").?.integer >= 10_000);
}

test "watchdog: resolveMobileCrashDirFromDocuments creates visible crashes folder under Documents" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tmp_buf: [512]u8 = undefined;
    const tmp_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &tmp_buf);
    const docs_root = tmp_buf[0..tmp_len];

    var crash_buf: [512]u8 = undefined;
    const crash_len = resolveMobileCrashDirFromDocuments(docs_root, &crash_buf);
    try std.testing.expect(crash_len > 0);
    const crash_dir = crash_buf[0..crash_len];
    try std.testing.expect(std.mem.endsWith(u8, crash_dir, "/crashes"));
    try std.testing.expect(std.mem.indexOf(u8, crash_dir[docs_root.len..], "/.") == null);
    try std.testing.expect(fs_util.isDirectoryOnDisk(@ptrCast(crash_buf[0..crash_len :0].ptr)));
}
