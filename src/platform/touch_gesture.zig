//! Touch Gesture Recognizer (`src/platform/touch_gesture.zig`).
//!
//! Translates raw single-touch and multi-touch events into normalized `PlatformContext`
//! pointer, scroll pan/fling, double-tap, long-press context-menu, and pinch-to-zoom signals
//! identically across iOS UIKit and Android NativeActivity hosts.

const std = @import("std");
const app_api = @import("app_api.zig");
const PlatformContext = app_api.PlatformContext;

pub const TouchSlopPt: f32 = 8.0;
pub const LongPressNs: u64 = 480 * std.time.ns_per_ms;
pub const DoubleTapNs: u64 = 320 * std.time.ns_per_ms;
pub const DoubleTapRadiusPt: f32 = 28.0;
pub const MinFlingSpeedPtPerSec: f32 = 65.0;
pub const MaxFlingSpeedPtPerSec: f32 = 4200.0;

pub const TouchGestureRecognizer = struct {
    touch_active: bool = false,
    moved_past_slop: bool = false,
    long_press_fired: bool = false,
    multi_touch: bool = false,
    fling_active: bool = false,

    start_x: f32 = 0,
    start_y: f32 = 0,
    last_x: f32 = 0,
    last_y: f32 = 0,
    down_time_ns: u64 = 0,
    last_move_ns: u64 = 0,

    tap_count: u8 = 0,
    last_tap_time_ns: u64 = 0,
    last_tap_x: f32 = 0,
    last_tap_y: f32 = 0,

    vel_x: f32 = 0,
    vel_y: f32 = 0,
    last_fling_ns: u64 = 0,

    prev_pinch_dist: f32 = 0,

    pub fn onTouchDown(self: *TouchGestureRecognizer, x: f32, y: f32, now_ns: u64, ctx: *PlatformContext) void {
        self.fling_active = false;
        self.vel_x = 0;
        self.vel_y = 0;
        self.touch_active = true;
        self.moved_past_slop = false;
        self.long_press_fired = false;
        self.multi_touch = false;
        self.prev_pinch_dist = 0;

        self.start_x = x;
        self.start_y = y;
        self.last_x = x;
        self.last_y = y;
        self.down_time_ns = now_ns;
        self.last_move_ns = now_ns;

        const is_consecutive_tap = self.last_tap_time_ns > 0 and
            now_ns >= self.last_tap_time_ns and
            (now_ns - self.last_tap_time_ns) <= DoubleTapNs and
            std.math.hypot(x - self.last_tap_x, y - self.last_tap_y) <= DoubleTapRadiusPt;
        self.tap_count = if (is_consecutive_tap) @min(self.tap_count + 1, 3) else 1;

        ctx.mouse_x = x;
        ctx.mouse_y = y;
        ctx.mouse_down = true;
        ctx.mouse_pressed = true;
        ctx.mouse_released = false;
        ctx.mouse_click_count = self.tap_count;
        ctx.touch_panning = false;
        ctx.right_mouse_down = false;
    }

    pub fn onTouchMove(self: *TouchGestureRecognizer, x: f32, y: f32, now_ns: u64, ctx: *PlatformContext) void {
        if (!self.touch_active) return;

        ctx.mouse_x = x;
        ctx.mouse_y = y;

        if (self.multi_touch or self.long_press_fired) {
            self.last_x = x;
            self.last_y = y;
            self.last_move_ns = now_ns;
            return;
        }

        const dx = x - self.last_x;
        const dy = y - self.last_y;
        const dist_from_start = std.math.hypot(x - self.start_x, y - self.start_y);

        if (!self.moved_past_slop and dist_from_start > TouchSlopPt) {
            self.moved_past_slop = true;
        }

        if (self.moved_past_slop) {
            ctx.touch_panning = true;
            ctx.scroll_dx += dx;
            ctx.scroll_dy += dy;

            const dt_ns = now_ns -| self.last_move_ns;
            if (dt_ns > 0) {
                const dt_s = std.math.clamp(@as(f32, @floatFromInt(dt_ns)) / 1_000_000_000.0, 0.001, 0.1);
                const inst_vx = std.math.clamp(dx / dt_s, -MaxFlingSpeedPtPerSec, MaxFlingSpeedPtPerSec);
                const inst_vy = std.math.clamp(dy / dt_s, -MaxFlingSpeedPtPerSec, MaxFlingSpeedPtPerSec);
                self.vel_x = inst_vx * 0.45 + self.vel_x * 0.55;
                self.vel_y = inst_vy * 0.45 + self.vel_y * 0.55;
            }
        }

        self.last_x = x;
        self.last_y = y;
        self.last_move_ns = now_ns;
    }

    pub fn onTouchUp(self: *TouchGestureRecognizer, x: f32, y: f32, now_ns: u64, ctx: *PlatformContext) void {
        ctx.mouse_x = x;
        ctx.mouse_y = y;
        ctx.mouse_down = false;
        self.touch_active = false;

        if (self.long_press_fired) {
            ctx.right_mouse_down = false;
            ctx.right_mouse_released = true;
            ctx.mouse_released = false;
            ctx.touch_panning = false;
        } else {
            ctx.mouse_released = true;
            if (self.moved_past_slop and !self.multi_touch) {
                ctx.touch_panning = true;
                const speed = std.math.hypot(self.vel_x, self.vel_y);
                if (now_ns -| self.last_move_ns < 90 * std.time.ns_per_ms and speed >= MinFlingSpeedPtPerSec) {
                    self.fling_active = true;
                    self.last_fling_ns = now_ns;
                    ctx.needs_continuous_redraw = true;
                } else {
                    self.vel_x = 0;
                    self.vel_y = 0;
                }
            } else if (!self.multi_touch) {
                self.last_tap_time_ns = now_ns;
                self.last_tap_x = x;
                self.last_tap_y = y;
            }
        }

        self.prev_pinch_dist = 0;
        self.multi_touch = false;
    }

    pub fn onPinchUpdate(self: *TouchGestureRecognizer, x0: f32, y0: f32, x1: f32, y1: f32, ctx: *PlatformContext) void {
        self.multi_touch = true;
        self.fling_active = false;
        ctx.touch_panning = true;

        const dist = std.math.hypot(x1 - x0, y1 - y0);
        ctx.mouse_x = (x0 + x1) * 0.5;
        ctx.mouse_y = (y0 + y1) * 0.5;

        if (self.prev_pinch_dist > 1.0) {
            ctx.magnify_delta += (dist - self.prev_pinch_dist) / @max(60.0, self.prev_pinch_dist);
        }
        self.prev_pinch_dist = dist;
    }

    pub fn stepFrame(self: *TouchGestureRecognizer, now_ns: u64, ctx: *PlatformContext) void {
        if (self.touch_active and !self.moved_past_slop and !self.multi_touch and !self.long_press_fired) {
            if ((now_ns -| self.down_time_ns) >= LongPressNs) {
                self.long_press_fired = true;
                ctx.mouse_down = false;
                ctx.right_mouse_down = true;
                ctx.right_mouse_pressed = true;
                ctx.touch_panning = false;
            } else {
                // Keep ticking until either the user moves/releases or long-press fires.
                ctx.needs_continuous_redraw = true;
            }
        }

        if (!self.touch_active and self.fling_active) {
            const dt_s = std.math.clamp(@as(f32, @floatFromInt(now_ns -| self.last_fling_ns)) / 1_000_000_000.0, 0.001, 0.050);
            self.last_fling_ns = now_ns;

            ctx.scroll_dx += self.vel_x * dt_s;
            ctx.scroll_dy += self.vel_y * dt_s;

            const decay = @exp(-5.5 * dt_s);
            self.vel_x *= decay;
            self.vel_y *= decay;

            if (std.math.hypot(self.vel_x, self.vel_y) < 12.0) {
                self.fling_active = false;
                self.vel_x = 0;
                self.vel_y = 0;
            } else {
                ctx.needs_continuous_redraw = true;
            }
        }
    }
};

test "TouchGestureRecognizer: tap and double-tap detection" {
    var rec = TouchGestureRecognizer{};
    var ctx = PlatformContext{ .is_touch_mode = true };

    const t0: u64 = 1_000_000_000;
    rec.onTouchDown(100, 120, t0, &ctx);
    try std.testing.expect(ctx.mouse_down);
    try std.testing.expect(ctx.mouse_pressed);
    try std.testing.expect(!ctx.touch_panning);
    try std.testing.expectEqual(@as(u8, 1), ctx.mouse_click_count);

    ctx.clearFrameInput();
    rec.onTouchUp(102, 121, t0 + 40 * std.time.ns_per_ms, &ctx);
    try std.testing.expect(!ctx.mouse_down);
    try std.testing.expect(ctx.mouse_released);
    try std.testing.expect(!ctx.touch_panning);

    ctx.clearFrameInput();
    rec.onTouchDown(105, 118, t0 + 180 * std.time.ns_per_ms, &ctx);
    try std.testing.expectEqual(@as(u8, 2), ctx.mouse_click_count);
}

test "TouchGestureRecognizer: drag pan past slop and momentum fling decay" {
    var rec = TouchGestureRecognizer{};
    var ctx = PlatformContext{ .is_touch_mode = true };

    const t0: u64 = 2_000_000_000;
    rec.onTouchDown(200, 300, t0, &ctx);
    ctx.clearFrameInput();

    // Small jitter within TouchSlopPt stays a non-panning touch
    rec.onTouchMove(201, 303, t0 + 16 * std.time.ns_per_ms, &ctx);
    try std.testing.expect(!ctx.touch_panning);
    try std.testing.expectEqual(@as(f32, 0), ctx.scroll_dy);

    // Move beyond TouchSlopPt -> switches to panning scroll
    rec.onTouchMove(201, 250, t0 + 32 * std.time.ns_per_ms, &ctx);
    try std.testing.expect(ctx.touch_panning);
    try std.testing.expect(ctx.scroll_dy < -40.0);

    rec.onTouchUp(201, 220, t0 + 48 * std.time.ns_per_ms, &ctx);
    try std.testing.expect(ctx.mouse_released);
    try std.testing.expect(ctx.touch_panning);
    try std.testing.expect(rec.fling_active);

    ctx.clearFrameInput();
    try std.testing.expect(!ctx.touch_panning);

    rec.stepFrame(t0 + 64 * std.time.ns_per_ms, &ctx);
    try std.testing.expect(ctx.scroll_dy < 0.0);
    try std.testing.expect(ctx.needs_continuous_redraw);
}

test "TouchGestureRecognizer: stationary long-press fires right-click context menu" {
    var rec = TouchGestureRecognizer{};
    var ctx = PlatformContext{ .is_touch_mode = true };

    const t0: u64 = 3_000_000_000;
    rec.onTouchDown(150, 180, t0, &ctx);
    ctx.clearFrameInput();

    rec.stepFrame(t0 + 200 * std.time.ns_per_ms, &ctx);
    try std.testing.expect(!ctx.right_mouse_pressed);
    try std.testing.expect(ctx.needs_continuous_redraw);

    ctx.needs_continuous_redraw = false;
    rec.stepFrame(t0 + LongPressNs, &ctx);
    try std.testing.expect(ctx.right_mouse_pressed);
    try std.testing.expect(ctx.right_mouse_down);
    try std.testing.expect(!ctx.mouse_down);

    ctx.clearFrameInput();
    rec.onTouchUp(150, 180, t0 + LongPressNs + 20 * std.time.ns_per_ms, &ctx);
    try std.testing.expect(ctx.right_mouse_released);
    try std.testing.expect(!ctx.mouse_released);
}

test "TouchGestureRecognizer: two-finger pinch updates magnify_delta" {
    var rec = TouchGestureRecognizer{};
    var ctx = PlatformContext{ .is_touch_mode = true };

    rec.onPinchUpdate(100, 200, 200, 200, &ctx);
    try std.testing.expectEqual(@as(f32, 0), ctx.magnify_delta);
    try std.testing.expect(ctx.touch_panning);

    rec.onPinchUpdate(80, 200, 220, 200, &ctx);
    try std.testing.expect(ctx.magnify_delta > 0.0);
}
