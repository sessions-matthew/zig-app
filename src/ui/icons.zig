//! Built-in Crisp Vector Icons (`src/ui/icons.zig`) for `ui.Context`.
//!
//! Renders resolution-independent Skia vector icons for activity bars, debug toolbars,
//! file trees, split pane controls, and modal actions without external image assets.

const std = @import("std");
const skia = @import("skia");
const c = skia.c;
const Color = skia.Color;
const Rect = skia.Rect;
const Canvas = skia.Canvas;
const Paint = skia.Paint;

/// Built-in crisp vector icons drawn via Skia primitives.
pub const Icon = enum(u8) {
    files,
    search,
    git,
    plugins,
    debug,
    cpu,
    board,
    waveform,
    pdf,
    play,
    play_outline,
    pause,
    step_over,
    step_into,
    step_out,
    restart,
    stop,
    gear,
    debug_console,
    breakpoint,
    refresh,
    bolt,
    terminal,
    agent,
    split_horizontal,
    split_vertical,
    arrow_left,
    arrow_right,
    chevron_right,
    chevron_down,
    folder,
    folder_open,
    close,
    step_backward,
    step_forward,
    volume_mute,
    volume_high,
    layout_sidebar_left,
    layout_panel_bottom,
    layout_sidebar_right,
    new_file,
    new_folder,
    collapse_all,
    plus,
    trash,
    ellipsis,
    keyboard,
    arrow_up,
    arrow_down,
    undo,
    redo,
    history,
    paperclip,
    copy,
    check,
    insert_code,
    send,
};

pub const IconButtonOptions = struct {
    w: f32 = 28.0,
    h: f32 = 34.0,
    active: bool = false,
    show_active_bar: bool = false,
    accent_color: ?u32 = null,
};

/// Draws a crisp Skia vector `Icon` centered inside `r` using `ctx.canvas` and `ctx.paint`.
pub fn drawIcon(ctx: anytype, icon: Icon, r: c.sk_rect_t, color: u32) void {
    drawIconCanvas(ctx.canvas, ctx.paint, icon, r, color);
}

/// Draws a crisp Skia vector `Icon` centered inside `r` directly on `canvas` with `paint`.
pub fn drawIconCanvas(canvas: Canvas, paint: Paint, icon: Icon, r: c.sk_rect_t, color: u32) void {
    const cx = (r.left + r.right) * 0.5;
    const cy = (r.top + r.bottom) * 0.5;
    paint.setStyle(.stroke);
    paint.setStrokeWidth(1.45);
    paint.setStrokeCap(.round);
    paint.setStrokeJoin(.round);
    paint.setColor(color);
    defer {
        paint.setStrokeCap(.butt);
        paint.setStrokeJoin(.miter);
    }

    switch (icon) {
        .files => {
            canvas.drawRoundRect(Rect.xywh(cx - 6.0, cy - 7.0, 12.0, 14.0), 2.0, 2.0, paint);
            canvas.drawLine(cx - 3.0, cy - 2.0, cx + 3.0, cy - 2.0, paint);
            canvas.drawLine(cx - 3.0, cy + 2.0, cx + 3.0, cy + 2.0, paint);
        },
        .search => {
            canvas.drawCircle(cx - 1.5, cy - 1.5, 5.5, paint);
            canvas.drawLine(cx + 2.5, cy + 2.5, cx + 7.0, cy + 7.0, paint);
        },
        .git => {
            canvas.drawCircle(cx - 4.0, cy - 5.0, 2.2, paint);
            canvas.drawCircle(cx - 4.0, cy + 5.0, 2.2, paint);
            canvas.drawCircle(cx + 4.0, cy - 1.0, 2.2, paint);
            canvas.drawLine(cx - 4.0, cy - 2.8, cx - 4.0, cy + 2.8, paint);
            canvas.drawLine(cx - 4.0, cy + 1.0, cx + 1.8, cy - 1.0, paint);
        },
        .plugins => {
            // 4-block extension grid with highlighted detached top-right block
            canvas.drawRoundRect(Rect.xywh(cx - 6.5, cy - 6.5, 5.5, 5.5), 1.4, 1.4, paint);
            canvas.drawRoundRect(Rect.xywh(cx - 6.5, cy + 1.0, 5.5, 5.5), 1.4, 1.4, paint);
            canvas.drawRoundRect(Rect.xywh(cx + 1.0, cy + 1.0, 5.5, 5.5), 1.4, 1.4, paint);
            const top_r = Rect.xywh(cx + 2.0, cy - 7.5, 5.5, 5.5);
            paint.setStyle(.fill);
            paint.setColor(Color.withAlpha(color, 50));
            canvas.drawRoundRect(top_r, 1.4, 1.4, paint);
            paint.setStyle(.stroke);
            paint.setColor(color);
            canvas.drawRoundRect(top_r, 1.4, 1.4, paint);
        },
        .debug => {
            // Iconic Run & Debug icon: crisp beetle carapace with jointed legs + top-left Play triangle badge
            const bx = cx + 1.6;
            const by = cy + 1.2;

            // 1. Bug carapace body (subtle tinted fill + rounded outline + wing division)
            const body_r = Rect.xywh(bx - 3.6, by - 2.6, 7.2, 8.8);
            paint.setStyle(.fill);
            paint.setColor(Color.withAlpha(color, 42));
            canvas.drawRoundRect(body_r, 3.6, 3.6, paint);

            // Bug head dome (filled)
            paint.setColor(color);
            canvas.drawCircle(bx, by - 3.4, 1.7, paint);

            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.4);
            canvas.drawRoundRect(body_r, 3.6, 3.6, paint);
            // Thorax line & central wing split
            canvas.drawLine(bx - 3.2, by - 0.2, bx + 3.2, by - 0.2, paint);
            canvas.drawLine(bx, by - 0.2, bx, by + 5.8, paint);

            // Antennae
            canvas.drawLine(bx - 0.9, by - 4.6, bx - 2.3, by - 6.3, paint);
            canvas.drawLine(bx + 0.9, by - 4.6, bx + 2.5, by - 6.3, paint);

            // 3 pairs of angled bug legs
            canvas.drawLine(bx - 3.6, by - 0.8, bx - 6.0, by - 2.0, paint);
            canvas.drawLine(bx + 3.6, by - 0.8, bx + 6.0, by - 2.0, paint);
            canvas.drawLine(bx - 3.8, by + 1.8, bx - 6.4, by + 1.8, paint);
            canvas.drawLine(bx + 3.8, by + 1.8, bx + 6.4, by + 1.8, paint);
            canvas.drawLine(bx - 3.4, by + 4.4, bx - 5.8, by + 5.8, paint);
            canvas.drawLine(bx + 3.4, by + 4.4, bx + 5.8, by + 5.8, paint);

            // 2. Top-left Play triangle badge
            if (skia.PathBuilder.init()) |pb| {
                defer pb.deinit();
                pb.moveTo(cx - 7.8, cy - 7.2);
                pb.lineTo(cx - 2.2, cy - 3.8);
                pb.lineTo(cx - 7.8, cy - 0.4);
                pb.close();
                if (pb.detach()) |path| {
                    defer path.deinit();
                    paint.setStyle(.fill);
                    paint.setColor(color);
                    canvas.drawPath(path, paint);
                } else |_| {}
            } else |_| {}
        },
        .cpu => {
            // Hardware IC package + inner silicon die + 3 pins per side
            const pkg_r = Rect.xywh(cx - 4.8, cy - 4.8, 9.6, 9.6);
            const die_r = Rect.xywh(cx - 2.1, cy - 2.1, 4.2, 4.2);
            paint.setStyle(.fill);
            paint.setColor(Color.withAlpha(color, 50));
            canvas.drawRoundRect(die_r, 0.8, 0.8, paint);
            paint.setStyle(.stroke);
            paint.setColor(color);
            canvas.drawRoundRect(pkg_r, 1.8, 1.8, paint);
            canvas.drawRoundRect(die_r, 0.8, 0.8, paint);

            const offsets = [_]f32{ -2.6, 0.0, 2.6 };
            for (offsets) |off| {
                canvas.drawLine(cx + off, cy - 7.4, cx + off, cy - 4.8, paint);
                canvas.drawLine(cx + off, cy + 4.8, cx + off, cy + 7.4, paint);
                canvas.drawLine(cx - 7.4, cy + off, cx - 4.8, cy + off, paint);
                canvas.drawLine(cx + 4.8, cy + off, cx + 7.4, cy + off, paint);
            }
        },
        .board => {
            // Single-Board Computer (BeagleBone Black) outline + dual P8/P9 headers + AM335x SoC + USR0-3 LEDs
            const pcb_r = Rect.xywh(cx - 7.2, cy - 6.0, 14.4, 12.0);
            const soc_r = Rect.xywh(cx - 2.3, cy - 2.1, 4.6, 4.6);
            paint.setStyle(.fill);
            paint.setColor(Color.withAlpha(color, 42));
            canvas.drawRoundRect(soc_r, 0.8, 0.8, paint);
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.35);
            paint.setColor(color);
            canvas.drawRoundRect(pcb_r, 2.2, 2.2, paint);
            canvas.drawRoundRect(soc_r, 0.8, 0.8, paint);

            // Dual P8 (top) & P9 (bottom) expansion header rails
            canvas.drawLine(cx - 4.8, cy - 4.0, cx + 4.8, cy - 4.0, paint);
            canvas.drawLine(cx - 4.8, cy + 4.0, cx + 4.8, cy + 4.0, paint);

            // 4 USR LEDs along the right board edge
            paint.setStyle(.fill);
            const led_ys = [_]f32{ -2.7, -0.9, 0.9, 2.7 };
            for (led_ys) |ly| {
                canvas.drawCircle(cx + 5.0, cy + ly, 0.75, paint);
            }
        },
        .waveform => {
            // Digital logic analyzer: top clock pulse train + bottom bus transition
            if (skia.PathBuilder.init()) |pb| {
                defer pb.deinit();
                pb.moveTo(cx - 7.2, cy - 0.5);
                pb.lineTo(cx - 4.5, cy - 0.5);
                pb.lineTo(cx - 4.5, cy - 5.5);
                pb.lineTo(cx - 0.5, cy - 5.5);
                pb.lineTo(cx - 0.5, cy - 0.5);
                pb.lineTo(cx + 3.5, cy - 0.5);
                pb.lineTo(cx + 3.5, cy - 5.5);
                pb.lineTo(cx + 7.2, cy - 5.5);
                if (pb.detach()) |path| {
                    defer path.deinit();
                    paint.setStyle(.stroke);
                    canvas.drawPath(path, paint);
                } else |_| {}
            } else |_| {}
            // Bottom bus hex envelope with X transition
            canvas.drawLine(cx - 7.2, cy + 2.5, cx - 1.5, cy + 2.5, paint);
            canvas.drawLine(cx - 7.2, cy + 6.0, cx - 1.5, cy + 6.0, paint);
            canvas.drawLine(cx - 1.5, cy + 2.5, cx + 1.5, cy + 6.0, paint);
            canvas.drawLine(cx - 1.5, cy + 6.0, cx + 1.5, cy + 2.5, paint);
            canvas.drawLine(cx + 1.5, cy + 2.5, cx + 7.2, cy + 2.5, paint);
            canvas.drawLine(cx + 1.5, cy + 6.0, cx + 7.2, cy + 6.0, paint);
        },
        .pdf => {
            // Document sheet with folded top-right corner + tinted header band + text rules
            const sheet_r = Rect.xywh(cx - 6.0, cy - 7.2, 12.0, 14.4);
            paint.setStyle(.fill);
            paint.setColor(Color.withAlpha(color, 38));
            canvas.drawRoundRect(Rect.xywh(cx - 6.0, cy - 7.2, 12.0, 4.6), 1.6, 1.6, paint);
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.4);
            paint.setColor(color);
            canvas.drawRoundRect(sheet_r, 1.8, 1.8, paint);
            // Top-right dog-ear fold & text lines
            canvas.drawLine(cx + 2.2, cy - 7.2, cx + 2.2, cy - 3.4, paint);
            canvas.drawLine(cx + 2.2, cy - 3.4, cx + 6.0, cy - 3.4, paint);
            canvas.drawLine(cx - 3.4, cy - 0.5, cx + 3.4, cy - 0.5, paint);
            canvas.drawLine(cx - 3.4, cy + 2.3, cx + 3.4, cy + 2.3, paint);
            canvas.drawLine(cx - 3.4, cy + 5.0, cx + 1.4, cy + 5.0, paint);
        },
        .play => {
            if (skia.PathBuilder.init()) |pb| {
                defer pb.deinit();
                pb.moveTo(cx - 3.8, cy - 4.8);
                pb.lineTo(cx + 4.6, cy);
                pb.lineTo(cx - 3.8, cy + 4.8);
                pb.close();
                if (pb.detach()) |path| {
                    defer path.deinit();
                    paint.setStyle(.fill);
                    paint.setColor(color);
                    canvas.drawPath(path, paint);
                } else |_| {}
            } else |_| {}
        },
        .play_outline => {
            if (skia.PathBuilder.init()) |pb| {
                defer pb.deinit();
                pb.moveTo(cx - 4.2, cy - 5.2);
                pb.lineTo(cx + 4.8, cy);
                pb.lineTo(cx - 4.2, cy + 5.2);
                pb.close();
                if (pb.detach()) |path| {
                    defer path.deinit();
                    paint.setStyle(.stroke);
                    paint.setStrokeWidth(1.5);
                    paint.setColor(color);
                    canvas.drawPath(path, paint);
                } else |_| {}
            } else |_| {}
        },
        .pause => {
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.6);
            canvas.drawLine(cx - 2.6, cy - 4.8, cx - 2.6, cy + 4.8, paint);
            canvas.drawLine(cx + 2.6, cy - 4.8, cx + 2.6, cy + 4.8, paint);
        },
        .restart => {
            paint.setStyle(.stroke);
            canvas.drawCircle(cx, cy + 0.5, 4.6, paint);
            canvas.drawLine(cx - 3.6, cy - 4.2, cx - 0.8, cy - 4.2, paint);
            canvas.drawLine(cx - 3.6, cy - 4.2, cx - 3.6, cy - 1.4, paint);
        },
        .stop => {
            paint.setStyle(.stroke);
            canvas.drawRoundRect(Rect.xywh(cx - 4.4, cy - 4.4, 8.8, 8.8), 1.2, 1.2, paint);
        },
        .gear => {
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.35);
            canvas.drawCircle(cx, cy, 2.2, paint);
            canvas.drawCircle(cx, cy, 4.4, paint);
            // 8 radial cog teeth (cardinal + diagonal)
            canvas.drawLine(cx, cy - 6.2, cx, cy - 4.4, paint);
            canvas.drawLine(cx, cy + 4.4, cx, cy + 6.2, paint);
            canvas.drawLine(cx - 6.2, cy, cx - 4.4, cy, paint);
            canvas.drawLine(cx + 4.4, cy, cx + 6.2, cy, paint);
            canvas.drawLine(cx - 4.4, cy - 4.4, cx - 3.1, cy - 3.1, paint);
            canvas.drawLine(cx + 3.1, cy + 3.1, cx + 4.4, cy + 4.4, paint);
            canvas.drawLine(cx + 4.4, cy - 4.4, cx + 3.1, cy - 3.1, paint);
            canvas.drawLine(cx - 3.1, cy + 3.1, cx - 4.4, cy + 4.4, paint);
        },
        .debug_console => {
            // Rounded console square with `>_` prompt inside
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.35);
            canvas.drawRoundRect(Rect.xywh(cx - 6.2, cy - 5.6, 12.4, 11.2), 2.0, 2.0, paint);
            canvas.drawLine(cx - 3.4, cy - 2.2, cx - 0.8, cy, paint);
            canvas.drawLine(cx - 0.8, cy, cx - 3.4, cy + 2.2, paint);
            canvas.drawLine(cx + 0.6, cy + 2.4, cx + 3.6, cy + 2.4, paint);
        },
        .step_over => {
            // Statement dot + curved arc jumping over it with right arrowhead
            paint.setStyle(.fill);
            canvas.drawCircle(cx, cy + 3.2, 1.8, paint);
            paint.setStyle(.stroke);
            if (skia.PathBuilder.init()) |pb| {
                defer pb.deinit();
                pb.moveTo(cx - 5.2, cy + 1.0);
                pb.quadTo(cx, cy - 6.2, cx + 5.2, cy + 1.0);
                if (pb.detach()) |path| {
                    defer path.deinit();
                    canvas.drawPath(path, paint);
                } else |_| {}
            } else |_| {}
            canvas.drawLine(cx + 2.4, cy + 0.6, cx + 5.2, cy + 1.0, paint);
            canvas.drawLine(cx + 4.6, cy - 2.0, cx + 5.2, cy + 1.0, paint);
        },
        .step_into => {
            // Downward arrow pointing into target dot
            paint.setStyle(.fill);
            canvas.drawCircle(cx, cy + 4.5, 1.8, paint);
            paint.setStyle(.stroke);
            canvas.drawLine(cx, cy - 5.5, cx, cy + 1.2, paint);
            canvas.drawLine(cx - 3.0, cy - 1.5, cx, cy + 1.5, paint);
            canvas.drawLine(cx + 3.0, cy - 1.5, cx, cy + 1.5, paint);
        },
        .step_out => {
            // Upward arrow leaving target dot
            paint.setStyle(.fill);
            canvas.drawCircle(cx, cy + 4.5, 1.8, paint);
            paint.setStyle(.stroke);
            canvas.drawLine(cx, cy + 1.5, cx, cy - 5.2, paint);
            canvas.drawLine(cx - 3.0, cy - 2.2, cx, cy - 5.2, paint);
            canvas.drawLine(cx + 3.0, cy - 2.2, cx, cy - 5.2, paint);
        },
        .breakpoint => {
            paint.setStyle(.fill);
            paint.setColor(Color.withAlpha(color, 65));
            canvas.drawCircle(cx, cy, 5.2, paint);
            paint.setColor(color);
            canvas.drawCircle(cx, cy, 3.2, paint);
        },
        .refresh => {
            canvas.drawCircle(cx, cy, 4.8, paint);
            canvas.drawLine(cx + 2.2, cy - 4.8, cx + 5.2, cy - 4.8, paint);
            canvas.drawLine(cx + 5.2, cy - 4.8, cx + 5.2, cy - 1.8, paint);
        },
        .bolt => {
            if (skia.PathBuilder.init()) |pb| {
                defer pb.deinit();
                pb.moveTo(cx + 1.0, cy - 5.8);
                pb.lineTo(cx - 4.0, cy + 0.5);
                pb.lineTo(cx + 0.2, cy + 0.5);
                pb.lineTo(cx - 1.0, cy + 5.8);
                pb.lineTo(cx + 4.0, cy - 0.5);
                pb.lineTo(cx - 0.2, cy - 0.5);
                pb.close();
                if (pb.detach()) |path| {
                    defer path.deinit();
                    paint.setStyle(.fill);
                    canvas.drawPath(path, paint);
                } else |_| {}
            } else |_| {}
        },
        .terminal => {
            canvas.drawRoundRect(Rect.xywh(cx - 7.0, cy - 5.0, 14.0, 10.0), 2.0, 2.0, paint);
            canvas.drawLine(cx - 7.0, cy + 1.0, cx + 7.0, cy + 1.0, paint);
        },
        .agent => {
            // Provider-neutral AI Agent / Bot icon: rounded head casing + antenna node + dual eyes + console bar
            const head_r = Rect.xywh(cx - 5.6, cy - 3.2, 11.2, 8.6);
            paint.setStyle(.fill);
            paint.setColor(Color.withAlpha(color, 38));
            canvas.drawRoundRect(head_r, 2.6, 2.6, paint);

            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.4);
            paint.setColor(color);
            canvas.drawRoundRect(head_r, 2.6, 2.6, paint);

            // Top antenna stem + filled tip node
            canvas.drawLine(cx, cy - 3.2, cx, cy - 5.2, paint);
            paint.setStyle(.fill);
            canvas.drawCircle(cx, cy - 5.9, 1.1, paint);

            // Side transceiver ticks
            paint.setStyle(.stroke);
            canvas.drawLine(cx - 7.0, cy + 1.1, cx - 5.6, cy + 1.1, paint);
            canvas.drawLine(cx + 5.6, cy + 1.1, cx + 7.0, cy + 1.1, paint);

            // Dual eyes + subtle mouth/console rule
            paint.setStyle(.fill);
            canvas.drawCircle(cx - 2.3, cy + 0.5, 1.15, paint);
            canvas.drawCircle(cx + 2.3, cy + 0.5, 1.15, paint);
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.25);
            canvas.drawLine(cx - 1.8, cy + 3.0, cx + 1.8, cy + 3.0, paint);
        },
        .split_horizontal => {
            const icon_r = Rect.xywh(cx - 7.0, cy - 6.5, 14.0, 13.0);
            canvas.drawRoundRect(icon_r, 2.0, 2.0, paint);
            canvas.drawLine(cx, icon_r.top, cx, icon_r.bottom, paint);
        },
        .split_vertical => {
            const icon_r = Rect.xywh(cx - 7.0, cy - 6.5, 14.0, 13.0);
            canvas.drawRoundRect(icon_r, 2.0, 2.0, paint);
            canvas.drawLine(icon_r.left, cy, icon_r.right, cy, paint);
        },
        .arrow_right => {
            canvas.drawLine(cx - 5.0, cy, cx + 4.5, cy, paint);
            canvas.drawLine(cx + 1.0, cy - 3.5, cx + 4.5, cy, paint);
            canvas.drawLine(cx + 1.0, cy + 3.5, cx + 4.5, cy, paint);
        },
        .arrow_left => {
            canvas.drawLine(cx + 5.0, cy, cx - 4.5, cy, paint);
            canvas.drawLine(cx - 1.0, cy - 3.5, cx - 4.5, cy, paint);
            canvas.drawLine(cx - 1.0, cy + 3.5, cx - 4.5, cy, paint);
        },
        .chevron_right => {
            canvas.drawLine(cx - 2.2, cy - 4.0, cx + 2.3, cy, paint);
            canvas.drawLine(cx + 2.3, cy, cx - 2.2, cy + 4.0, paint);
        },
        .chevron_down => {
            canvas.drawLine(cx - 4.0, cy - 2.0, cx, cy + 2.5, paint);
            canvas.drawLine(cx, cy + 2.5, cx + 4.0, cy - 2.0, paint);
        },
        .folder => {
            canvas.drawRoundRect(Rect.xywh(cx - 6.5, cy - 3.5, 13.0, 9.0), 1.6, 1.6, paint);
            canvas.drawLine(cx - 6.0, cy - 5.2, cx - 1.5, cy - 5.2, paint);
            canvas.drawLine(cx - 1.5, cy - 5.2, cx + 0.5, cy - 3.5, paint);
        },
        .folder_open => {
            canvas.drawRoundRect(Rect.xywh(cx - 6.5, cy - 2.5, 13.0, 8.0), 1.6, 1.6, paint);
            canvas.drawLine(cx - 6.0, cy - 5.0, cx - 1.2, cy - 5.0, paint);
            canvas.drawLine(cx - 1.2, cy - 5.0, cx + 0.8, cy - 2.5, paint);
            canvas.drawLine(cx - 4.5, cy + 1.5, cx + 4.5, cy + 1.5, paint);
        },
        .close => {
            const d: f32 = 3.8;
            canvas.drawLine(cx - d, cy - d, cx + d, cy + d, paint);
            canvas.drawLine(cx + d, cy - d, cx - d, cy + d, paint);
        },
        .step_backward => {
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.5);
            paint.setStrokeCap(.round);
            canvas.drawLine(cx - 4.2, cy - 4.5, cx - 4.2, cy + 4.5, paint);

            paint.setStyle(.fill);
            if (skia.PathBuilder.init()) |pb| {
                defer pb.deinit();
                pb.moveTo(cx - 2.6, cy);
                pb.lineTo(cx + 0.6, cy - 4.2);
                pb.lineTo(cx + 0.6, cy + 4.2);
                pb.close();

                pb.moveTo(cx + 1.4, cy);
                pb.lineTo(cx + 4.6, cy - 4.2);
                pb.lineTo(cx + 4.6, cy + 4.2);
                pb.close();
                if (pb.detach()) |path| {
                    defer path.deinit();
                    canvas.drawPath(path, paint);
                } else |_| {}
            } else |_| {}
        },
        .step_forward => {
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.5);
            paint.setStrokeCap(.round);
            canvas.drawLine(cx + 4.2, cy - 4.5, cx + 4.2, cy + 4.5, paint);

            paint.setStyle(.fill);
            if (skia.PathBuilder.init()) |pb| {
                defer pb.deinit();
                pb.moveTo(cx - 4.6, cy - 4.2);
                pb.lineTo(cx - 1.4, cy);
                pb.lineTo(cx - 4.6, cy + 4.2);
                pb.close();

                pb.moveTo(cx - 0.6, cy - 4.2);
                pb.lineTo(cx + 2.6, cy);
                pb.lineTo(cx - 0.6, cy + 4.2);
                pb.close();
                if (pb.detach()) |path| {
                    defer path.deinit();
                    canvas.drawPath(path, paint);
                } else |_| {}
            } else |_| {}
        },
        .volume_mute => {
            // Speaker base rectangle
            paint.setStyle(.fill);
            canvas.drawRoundRect(Rect.xywh(cx - 6.5, cy - 2.5, 3.0, 5.0), 0.6, 0.6, paint);

            // Expanding speaker cone
            if (skia.PathBuilder.init()) |pb| {
                defer pb.deinit();
                pb.moveTo(cx - 3.8, cy - 2.5);
                pb.lineTo(cx - 0.8, cy - 5.0);
                pb.lineTo(cx - 0.8, cy + 5.0);
                pb.lineTo(cx - 3.8, cy + 2.5);
                pb.close();
                if (pb.detach()) |path| {
                    defer path.deinit();
                    canvas.drawPath(path, paint);
                } else |_| {}
            } else |_| {}

            // Mute "X"
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.4);
            paint.setStrokeCap(.round);
            canvas.drawLine(cx + 2.0, cy - 2.8, cx + 6.0, cy + 2.8, paint);
            canvas.drawLine(cx + 6.0, cy - 2.8, cx + 2.0, cy + 2.8, paint);
        },
        .volume_high => {
            // Speaker base rectangle
            paint.setStyle(.fill);
            canvas.drawRoundRect(Rect.xywh(cx - 6.5, cy - 2.5, 3.0, 5.0), 0.6, 0.6, paint);

            // Expanding speaker cone
            if (skia.PathBuilder.init()) |pb| {
                defer pb.deinit();
                pb.moveTo(cx - 3.8, cy - 2.5);
                pb.lineTo(cx - 0.8, cy - 5.0);
                pb.lineTo(cx - 0.8, cy + 5.0);
                pb.lineTo(cx - 3.8, cy + 2.5);
                pb.close();
                if (pb.detach()) |path| {
                    defer path.deinit();
                    canvas.drawPath(path, paint);
                } else |_| {}
            } else |_| {}

            // Sound wave arcs
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.3);
            paint.setStrokeCap(.round);
            if (skia.PathBuilder.init()) |pb| {
                defer pb.deinit();
                pb.moveTo(cx + 1.8, cy - 2.2);
                pb.quadTo(cx + 3.2, cy, cx + 1.8, cy + 2.2);
                pb.moveTo(cx + 4.2, cy - 4.4);
                pb.quadTo(cx + 6.4, cy, cx + 4.2, cy + 4.4);
                if (pb.detach()) |path| {
                    defer path.deinit();
                    canvas.drawPath(path, paint);
                } else |_| {}
            } else |_| {}
        },
        .layout_sidebar_left => {
            const box_r = Rect.xywh(cx - 6.5, cy - 5.5, 13.0, 11.0);
            paint.setStyle(.fill);
            paint.setColor(Color.withAlpha(color, 175));
            canvas.drawRect(Rect.xywh(box_r.left, box_r.top, 4.5, 11.0), paint);
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.3);
            paint.setColor(color);
            canvas.drawRoundRect(box_r, 1.8, 1.8, paint);
            canvas.drawLine(box_r.left + 4.5, box_r.top, box_r.left + 4.5, box_r.bottom, paint);
        },
        .layout_panel_bottom => {
            const box_r = Rect.xywh(cx - 6.5, cy - 5.5, 13.0, 11.0);
            paint.setStyle(.fill);
            paint.setColor(Color.withAlpha(color, 175));
            canvas.drawRect(Rect.xywh(box_r.left, box_r.bottom - 4.0, 13.0, 4.0), paint);
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.3);
            paint.setColor(color);
            canvas.drawRoundRect(box_r, 1.8, 1.8, paint);
            canvas.drawLine(box_r.left, box_r.bottom - 4.0, box_r.right, box_r.bottom - 4.0, paint);
        },
        .layout_sidebar_right => {
            const box_r = Rect.xywh(cx - 6.5, cy - 5.5, 13.0, 11.0);
            paint.setStyle(.fill);
            paint.setColor(Color.withAlpha(color, 175));
            canvas.drawRect(Rect.xywh(box_r.right - 4.5, box_r.top, 4.5, 11.0), paint);
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.3);
            paint.setColor(color);
            canvas.drawRoundRect(box_r, 1.8, 1.8, paint);
            canvas.drawLine(box_r.right - 4.5, box_r.top, box_r.right - 4.5, box_r.bottom, paint);
        },
        .new_file => {
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.25);
            canvas.drawRoundRect(Rect.xywh(cx - 4.5, cy - 5.5, 9.0, 11.0), 1.4, 1.4, paint);
            // Small + badge bottom-right
            paint.setStrokeWidth(1.35);
            canvas.drawLine(cx + 0.5, cy + 2.5, cx + 5.5, cy + 2.5, paint);
            canvas.drawLine(cx + 3.0, cy, cx + 3.0, cy + 5.0, paint);
        },
        .new_folder => {
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.25);
            canvas.drawRoundRect(Rect.xywh(cx - 5.5, cy - 3.0, 11.0, 7.5), 1.4, 1.4, paint);
            canvas.drawLine(cx - 5.2, cy - 4.6, cx - 1.2, cy - 4.6, paint);
            canvas.drawLine(cx - 1.2, cy - 4.6, cx + 0.4, cy - 3.0, paint);
            paint.setStrokeWidth(1.35);
            canvas.drawLine(cx + 1.0, cy + 2.5, cx + 5.8, cy + 2.5, paint);
            canvas.drawLine(cx + 3.4, cy + 0.1, cx + 3.4, cy + 4.9, paint);
        },
        .collapse_all => {
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.2);
            canvas.drawRoundRect(Rect.xywh(cx - 3.5, cy - 5.0, 8.5, 8.5), 1.2, 1.2, paint);
            canvas.drawRoundRect(Rect.xywh(cx - 5.5, cy - 3.0, 8.5, 8.5), 1.2, 1.2, paint);
            canvas.drawLine(cx - 3.2, cy + 1.2, cx + 0.8, cy + 1.2, paint);
        },
        .plus => {
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.4);
            canvas.drawLine(cx - 4.5, cy, cx + 4.5, cy, paint);
            canvas.drawLine(cx, cy - 4.5, cx, cy + 4.5, paint);
        },
        .trash => {
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.25);
            canvas.drawLine(cx - 5.0, cy - 3.5, cx + 5.0, cy - 3.5, paint);
            canvas.drawLine(cx - 1.8, cy - 5.5, cx + 1.8, cy - 5.5, paint);
            canvas.drawRoundRect(Rect.xywh(cx - 3.8, cy - 3.5, 7.6, 8.5), 1.2, 1.2, paint);
            canvas.drawLine(cx - 1.4, cy - 1.2, cx - 1.4, cy + 2.8, paint);
            canvas.drawLine(cx + 1.4, cy - 1.2, cx + 1.4, cy + 2.8, paint);
        },
        .ellipsis => {
            paint.setStyle(.fill);
            canvas.drawCircle(cx - 4.0, cy, 1.15, paint);
            canvas.drawCircle(cx, cy, 1.15, paint);
            canvas.drawCircle(cx + 4.0, cy, 1.15, paint);
        },
        .keyboard => {
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.3);
            canvas.drawRoundRect(Rect.xywh(cx - 7.0, cy - 4.5, 14.0, 9.5), 1.8, 1.8, paint);
            // Key ticks across top two rows
            paint.setStyle(.fill);
            var kx: f32 = cx - 4.8;
            while (kx <= cx + 4.8 + 0.1) : (kx += 2.4) {
                canvas.drawCircle(kx, cy - 2.0, 0.7, paint);
                canvas.drawCircle(kx, cy + 0.2, 0.7, paint);
            }
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.25);
            canvas.drawLine(cx - 3.5, cy + 2.6, cx + 3.5, cy + 2.6, paint);
        },
        .arrow_up => {
            canvas.drawLine(cx, cy + 5.0, cx, cy - 4.5, paint);
            canvas.drawLine(cx - 3.5, cy - 1.0, cx, cy - 4.5, paint);
            canvas.drawLine(cx + 3.5, cy - 1.0, cx, cy - 4.5, paint);
        },
        .arrow_down => {
            canvas.drawLine(cx, cy - 5.0, cx, cy + 4.5, paint);
            canvas.drawLine(cx - 3.5, cy + 1.0, cx, cy + 4.5, paint);
            canvas.drawLine(cx + 3.5, cy + 1.0, cx, cy + 4.5, paint);
        },
        .undo => {
            canvas.drawLine(cx - 4.5, cy - 1.0, cx + 2.0, cy - 1.0, paint);
            canvas.drawLine(cx + 2.0, cy - 1.0, cx + 4.5, cy + 1.5, paint);
            canvas.drawLine(cx + 4.5, cy + 1.5, cx + 2.0, cy + 4.0, paint);
            canvas.drawLine(cx + 2.0, cy + 4.0, cx - 2.5, cy + 4.0, paint);
            // Left-pointing arrowhead at (cx - 4.5, cy - 1.0)
            canvas.drawLine(cx - 1.5, cy - 3.8, cx - 4.5, cy - 1.0, paint);
            canvas.drawLine(cx - 1.5, cy + 1.8, cx - 4.5, cy - 1.0, paint);
        },
        .redo => {
            canvas.drawLine(cx + 4.5, cy - 1.0, cx - 2.0, cy - 1.0, paint);
            canvas.drawLine(cx - 2.0, cy - 1.0, cx - 4.5, cy + 1.5, paint);
            canvas.drawLine(cx - 4.5, cy + 1.5, cx - 2.0, cy + 4.0, paint);
            canvas.drawLine(cx - 2.0, cy + 4.0, cx + 2.5, cy + 4.0, paint);
            // Right-pointing arrowhead at (cx + 4.5, cy - 1.0)
            canvas.drawLine(cx + 1.5, cy - 3.8, cx + 4.5, cy - 1.0, paint);
            canvas.drawLine(cx + 1.5, cy + 1.8, cx + 4.5, cy - 1.0, paint);
        },
        .history => {
            // Clock arc (~270 deg counter-clockwise from 7:30 through 6/3/12 to 10:30) + rewind arrow + hands
            const c_x = cx + 0.4;
            const c_y = cy;
            const radius: f32 = 5.2;
            const k: f32 = 0.265216 * radius;
            if (skia.PathBuilder.init()) |pb| {
                defer pb.deinit();
                var a0: f32 = std.math.degreesToRadians(@as(f32, 135.0));
                pb.moveTo(c_x + @cos(a0) * radius, c_y + @sin(a0) * radius);
                var seg: usize = 0;
                while (seg < 6) : (seg += 1) {
                    const a1 = a0 - std.math.degreesToRadians(@as(f32, 45.0));
                    const p0x = c_x + @cos(a0) * radius;
                    const p0y = c_y + @sin(a0) * radius;
                    const p1x = c_x + @cos(a1) * radius;
                    const p1y = c_y + @sin(a1) * radius;
                    const c1x = p0x + @sin(a0) * k;
                    const c1y = p0y - @cos(a0) * k;
                    const c2x = p1x - @sin(a1) * k;
                    const c2y = p1y + @cos(a1) * k;
                    pb.cubicTo(c1x, c1y, c2x, c2y, p1x, p1y);
                    a0 = a1;
                }
                if (pb.detach()) |path| {
                    defer path.deinit();
                    paint.setStyle(.stroke);
                    canvas.drawPath(path, paint);
                } else |_| {}
            } else |_| {}
            // Counter-clockwise arrowhead at 10:30 (a = -135 deg)
            const tip_x = c_x - 3.68;
            const tip_y = c_y - 3.68;
            canvas.drawLine(tip_x, tip_y - 2.7, tip_x, tip_y, paint);
            canvas.drawLine(tip_x + 2.7, tip_y, tip_x, tip_y, paint);
            // Clock hands
            canvas.drawLine(c_x, c_y - 2.6, c_x, c_y, paint);
            canvas.drawLine(c_x, c_y, c_x + 2.1, c_y + 1.4, paint);
        },
        .paperclip => {
            // Diagonal attachment clip along 45 deg axis u=(0.7071,-0.7071), n=(-0.7071,-0.7071)
            const sc: f32 = 1.12;
            const d: f32 = 0.70710678 * sc;
            const px = struct {
                fn x(cx0: f32, d0: f32, s: f32, w: f32) f32 {
                    return cx0 + (s - w) * d0;
                }
                fn y(cy0: f32, d0: f32, s: f32, w: f32) f32 {
                    return cy0 - (s + w) * d0;
                }
            };
            if (skia.PathBuilder.init()) |pb| {
                defer pb.deinit();
                const k1: f32 = 0.55228475 * 1.3;
                const k2: f32 = 0.55228475 * 2.6;
                pb.moveTo(px.x(cx, d, 2.5, 0.0), px.y(cy, d, 2.5, 0.0));
                pb.lineTo(px.x(cx, d, -2.5, 0.0), px.y(cy, d, -2.5, 0.0));
                pb.cubicTo(
                    px.x(cx, d, -2.5 - k1, 0.0),
                    px.y(cy, d, -2.5 - k1, 0.0),
                    px.x(cx, d, -3.8, 1.3 - k1),
                    px.y(cy, d, -3.8, 1.3 - k1),
                    px.x(cx, d, -3.8, 1.3),
                    px.y(cy, d, -3.8, 1.3),
                );
                pb.cubicTo(
                    px.x(cx, d, -3.8, 1.3 + k1),
                    px.y(cy, d, -3.8, 1.3 + k1),
                    px.x(cx, d, -2.5 - k1, 2.6),
                    px.y(cy, d, -2.5 - k1, 2.6),
                    px.x(cx, d, -2.5, 2.6),
                    px.y(cy, d, -2.5, 2.6),
                );
                pb.lineTo(px.x(cx, d, 2.8, 2.6), px.y(cy, d, 2.8, 2.6));
                pb.cubicTo(
                    px.x(cx, d, 2.8 + k2, 2.6),
                    px.y(cy, d, 2.8 + k2, 2.6),
                    px.x(cx, d, 5.4, k2),
                    px.y(cy, d, 5.4, k2),
                    px.x(cx, d, 5.4, 0.0),
                    px.y(cy, d, 5.4, 0.0),
                );
                pb.cubicTo(
                    px.x(cx, d, 5.4, -k2),
                    px.y(cy, d, 5.4, -k2),
                    px.x(cx, d, 2.8 + k2, -2.6),
                    px.y(cy, d, 2.8 + k2, -2.6),
                    px.x(cx, d, 2.8, -2.6),
                    px.y(cy, d, 2.8, -2.6),
                );
                pb.lineTo(px.x(cx, d, -3.0, -2.6), px.y(cy, d, -3.0, -2.6));
                if (pb.detach()) |path| {
                    defer path.deinit();
                    paint.setStyle(.stroke);
                    canvas.drawPath(path, paint);
                } else |_| {}
            } else |_| {}
        },
        .copy => {
            // Front rounded sheet
            canvas.drawRoundRect(Rect.xywh(cx - 1.6, cy - 1.6, 7.2, 8.4), 1.4, 1.4, paint);
            // Back overlapping rounded sheet (top & left perimeter)
            if (skia.PathBuilder.init()) |pb| {
                defer pb.deinit();
                pb.moveTo(cx - 1.6, cy + 2.2);
                pb.lineTo(cx - 3.8, cy + 2.2);
                pb.quadTo(cx - 5.2, cy + 2.2, cx - 5.2, cy + 0.8);
                pb.lineTo(cx - 5.2, cy - 4.8);
                pb.quadTo(cx - 5.2, cy - 6.2, cx - 3.8, cy - 6.2);
                pb.lineTo(cx + 0.6, cy - 6.2);
                pb.quadTo(cx + 2.0, cy - 6.2, cx + 2.0, cy - 4.8);
                pb.lineTo(cx + 2.0, cy - 1.6);
                if (pb.detach()) |path| {
                    defer path.deinit();
                    paint.setStyle(.stroke);
                    canvas.drawPath(path, paint);
                } else |_| {}
            } else |_| {}
        },
        .check => {
            canvas.drawLine(cx - 4.2, cy + 0.4, cx - 1.2, cy + 3.4, paint);
            canvas.drawLine(cx - 1.2, cy + 3.4, cx + 4.4, cy - 3.2, paint);
        },
        .insert_code => {
            // Horizontal arrow pointing right into a code bracket `]`
            canvas.drawLine(cx - 5.8, cy, cx + 0.4, cy, paint);
            canvas.drawLine(cx - 2.0, cy - 2.6, cx + 0.4, cy, paint);
            canvas.drawLine(cx - 2.0, cy + 2.6, cx + 0.4, cy, paint);
            canvas.drawLine(cx + 2.4, cy - 4.8, cx + 5.0, cy - 4.8, paint);
            canvas.drawLine(cx + 5.0, cy - 4.8, cx + 5.0, cy + 4.8, paint);
            canvas.drawLine(cx + 5.0, cy + 4.8, cx + 2.4, cy + 4.8, paint);
        },
        .send => {
            // Crisp paper-plane arrow angled up-right with center fold
            if (skia.PathBuilder.init()) |pb| {
                defer pb.deinit();
                pb.moveTo(cx - 5.6, cy - 1.2);
                pb.lineTo(cx + 5.4, cy - 5.4);
                pb.lineTo(cx + 1.2, cy + 5.6);
                pb.lineTo(cx - 0.6, cy + 0.6);
                pb.close();
                if (pb.detach()) |path| {
                    defer path.deinit();
                    paint.setStyle(.stroke);
                    canvas.drawPath(path, paint);
                } else |_| {}
            } else |_| {}
            canvas.drawLine(cx - 0.6, cy + 0.6, cx + 5.4, cy - 5.4, paint);
        },
    }
}

test "Icon: drawIcon renders all built-in vector icon variants" {
    const surface = try skia.Surface.initRasterN32Premul(128, 128);
    defer surface.deinit();
    const paint = try Paint.init();
    defer paint.deinit();
    paint.setAntiAlias(true);

    const DummyCtx = struct {
        canvas: Canvas,
        paint: Paint,
    };
    const dummy = DummyCtx{
        .canvas = surface.canvas(),
        .paint = paint,
    };

    for (std.enums.values(Icon)) |icon| {
        drawIcon(dummy, icon, Rect.xywh(8, 8, 28, 28), Color.white);
    }

    // Verify provider-neutral `.agent` bot icon renders non-zero pixels at 15x15 and 28x28
    const sizes = [_]f32{ 15.0, 28.0 };
    for (sizes) |sz| {
        var px_buf: [32 * 32]u32 = @splat(0);
        const direct_surf = try skia.Surface.initRasterDirect(
            skia.ImageInfo.initN32Premul(32, 32),
            @ptrCast(&px_buf),
            32 * @sizeOf(u32),
        );
        defer direct_surf.deinit();
        const direct_canvas = direct_surf.canvas();
        direct_canvas.clear(Color.transparent);
        const direct_dummy = DummyCtx{
            .canvas = direct_canvas,
            .paint = paint,
        };
        drawIcon(direct_dummy, .agent, Rect.xywh(2.0, 2.0, sz, sz), Color.white);
        var lit_pixels: usize = 0;
        for (px_buf) |px| {
            if (px != 0) lit_pixels += 1;
        }
        try std.testing.expect(lit_pixels > 0);
    }
}
