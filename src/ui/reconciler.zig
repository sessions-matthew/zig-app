//! Two-Pass Layout Settling & Retained Widget-Tree Damage Reconciler (`src/ui/reconciler.zig`).
//!
//! Eliminates 1-frame stale layout/scroll renders via bounded CPU-only `Pass.input` settle
//! re-passes and eliminates dropped invalidations via a double-buffered `WidgetCommitEntry`
//! commit/staging diff table that automatically emits integer pixel-snapped dirty regions for
//! mounted, unmounted, moved/resized, clipped, visually mutated, and z-reordered widgets.

const std = @import("std");
const skia = @import("skia");
const c = skia.c;
const Rect = skia.Rect;
const platform = @import("platform");
const PlatformContext = platform.PlatformContext;
const root = @import("root.zig");
const app_runner = @import("app_runner.zig");

pub const MaxTrackedWidgets: usize = 2048;
pub const BucketCount: usize = 4096;
pub const EmptySlot: u16 = 0xFFFF;
pub const MaxSettlePasses: u8 = 3;
pub const DefaultAaPadPx: f32 = 0.0;

pub const WidgetCommitEntry = struct {
    wid: u64 = 0,
    bounds: c.sk_rect_t = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },
    clip_rect: c.sk_rect_t = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },
    visual_hash: u64 = 0,
    z_order: u32 = 0,
    paint_seq: u32 = 0,
};

pub const ReconcilerStats = struct {
    tracked_count: u32 = 0,
    added_count: u32 = 0,
    removed_count: u32 = 0,
    updated_count: u32 = 0,
    moved_count: u32 = 0,
    reordered_count: u32 = 0,
    settle_passes: u8 = 1,
    dirty_rect_count: u8 = 0,
    dirty_pct: f32 = 0.0,
    frame_painted: bool = false,
    overflowed: bool = false,
};

/// Structural, padding-free 64-bit hash over scalars, enums, arrays, slices, optionals,
/// structs, tagged unions, and pointer addresses (for opaque handles like fonts/paints).
pub fn hashValueFields(value: anytype) u64 {
    var hasher = std.hash.Wyhash.init(0x9e3779b97f4a7c15);
    hashValueInto(&hasher, value);
    const out = hasher.final();
    return if (out == 0) 1 else out;
}

fn hashValueInto(hasher: *std.hash.Wyhash, value: anytype) void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .void => hasher.update(&.{0x01}),
        .null => hasher.update(&.{0x02}),
        .bool => {
            const b: u8 = if (value) 1 else 0;
            hasher.update(&.{b});
        },
        .int => {
            hasher.update(std.mem.asBytes(&value));
        },
        .comptime_int => {
            const v: i128 = value;
            hasher.update(std.mem.asBytes(&v));
        },
        .float => {
            if (std.math.isNan(value)) {
                hasher.update(&.{ 0xff, 0x7f, 0x00, 0x01 });
            } else {
                const canonical: T = if (value == 0) 0 else value;
                hasher.update(std.mem.asBytes(&canonical));
            }
        },
        .comptime_float => {
            const f: f64 = value;
            hashValueInto(hasher, f);
        },
        .@"enum" => {
            const tag_val: i128 = @backingInt(value);
            hasher.update(std.mem.asBytes(&tag_val));
        },
        .optional => {
            if (value) |payload| {
                hasher.update(&.{1});
                hashValueInto(hasher, payload);
            } else {
                hasher.update(&.{0});
            }
        },
        .array => |arr| {
            const len: usize = arr.len;
            hasher.update(std.mem.asBytes(&len));
            if (arr.child == u8) {
                hasher.update(&value);
            } else {
                for (value) |item| {
                    hashValueInto(hasher, item);
                }
            }
        },
        .pointer => |ptr_info| {
            switch (ptr_info.size) {
                .slice => {
                    const len: usize = value.len;
                    hasher.update(std.mem.asBytes(&len));
                    if (ptr_info.child == u8) {
                        if (len > 0) hasher.update(value);
                    } else {
                        for (value) |item| {
                            hashValueInto(hasher, item);
                        }
                    }
                },
                .one, .many, .c => {
                    const addr: usize = @intFromPtr(value);
                    hasher.update(std.mem.asBytes(&addr));
                },
            }
        },
        .@"struct" => |st_info| {
            inline for (st_info.field_names) |fname| {
                hasher.update(fname);
                hashValueInto(hasher, @field(value, fname));
            }
        },
        .@"union" => |un_info| {
            if (un_info.tag_type) |TagT| {
                const active: TagT = std.meta.activeTag(value);
                hashValueInto(hasher, active);
                switch (value) {
                    inline else => |payload| hashValueInto(hasher, payload),
                }
            } else {
                const sz: usize = @sizeOf(T);
                hasher.update(std.mem.asBytes(&sz));
            }
        },
        .@"fn" => {
            const addr: usize = @intFromPtr(&value);
            hasher.update(std.mem.asBytes(&addr));
        },
        else => {},
    }
}

pub fn intersectRect(a: c.sk_rect_t, b: c.sk_rect_t) c.sk_rect_t {
    const left = @max(a.left, b.left);
    const top = @max(a.top, b.top);
    const right = @min(a.right, b.right);
    const bottom = @min(a.bottom, b.bottom);
    if (right <= left or bottom <= top) {
        return .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    }
    return .{ .left = left, .top = top, .right = right, .bottom = bottom };
}

pub fn rectsApproxEql(a: c.sk_rect_t, b: c.sk_rect_t) bool {
    const eps: f32 = 0.05;
    return @abs(a.left - b.left) <= eps and
        @abs(a.top - b.top) <= eps and
        @abs(a.right - b.right) <= eps and
        @abs(a.bottom - b.bottom) <= eps;
}

/// Snaps `rect` outward to integer device-independent pixels and clamps within `bounds`.
pub fn snapDamageToPixelGrid(rect: c.sk_rect_t, bounds: c.sk_rect_t) c.sk_rect_t {
    if (rect.right <= rect.left or rect.bottom <= rect.top) {
        return .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    }
    const left = @max(bounds.left, @floor(rect.left));
    const top = @max(bounds.top, @floor(rect.top));
    const right = @min(bounds.right, @ceil(rect.right));
    const bottom = @min(bounds.bottom, @ceil(rect.bottom));
    if (right <= left or bottom <= top) {
        return .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    }
    return .{ .left = left, .top = top, .right = right, .bottom = bottom };
}

pub fn snapContextDamageToPixelGrid(uic: anytype, bounds: c.sk_rect_t) void {
    if (uic.damage_list.len > 0) {
        var tmp_rects: [8]c.sk_rect_t = undefined;
        const n = uic.damage_list.len;
        for (0..n) |i| {
            tmp_rects[i] = uic.damage_list.rects[i];
        }
        uic.damage_list.clear();
        uic.dirty_rect = null;
        for (0..n) |i| {
            const snapped = snapDamageToPixelGrid(tmp_rects[i], bounds);
            if (snapped.right > snapped.left and snapped.bottom > snapped.top) {
                uic.damage_list.add(snapped);
                uic.dirty_rect = if (uic.dirty_rect) |d| Rect.unionRect(d, snapped) else snapped;
            }
        }
    } else if (uic.dirty_rect) |raw| {
        const snapped = snapDamageToPixelGrid(raw, bounds);
        if (snapped.right > snapped.left and snapped.bottom > snapped.top) {
            uic.dirty_rect = snapped;
            uic.damage_list.add(snapped);
        } else {
            uic.dirty_rect = null;
        }
    }
}

/// Fixed-capacity retained widget diff table using double-buffered committed/staging arrays.
/// Zero heap allocations per frame.
pub const Reconciler = struct {
    committed: [MaxTrackedWidgets]WidgetCommitEntry = undefined,
    committed_count: usize = 0,
    committed_buckets: [BucketCount]u16 = @splat(EmptySlot),
    committed_matched: [MaxTrackedWidgets]bool = @splat(false),

    staging: [MaxTrackedWidgets]WidgetCommitEntry = undefined,
    staging_count: usize = 0,
    staging_buckets: [BucketCount]u16 = @splat(EmptySlot),
    staging_overflowed: bool = false,

    seen_keys: [BucketCount]u64 = @splat(0),
    seen_counts: [BucketCount]u16 = @splat(0),
    seen_touched: [MaxTrackedWidgets]u16 = @splat(0),
    seen_touched_len: usize = 0,

    last_root_w: f32 = 0,
    last_root_h: f32 = 0,
    has_committed_frame: bool = false,
    aa_pad: f32 = DefaultAaPadPx,
    last_stats: ReconcilerStats = .{},

    pub fn reset(self: *Reconciler) void {
        self.committed_count = 0;
        self.staging_count = 0;
        self.staging_overflowed = false;
        self.has_committed_frame = false;
        @memset(&self.committed_buckets, EmptySlot);
        @memset(&self.staging_buckets, EmptySlot);
        @memset(&self.seen_keys, 0);
        @memset(&self.seen_counts, 0);
        self.seen_touched_len = 0;
        self.last_root_w = 0;
        self.last_root_h = 0;
        self.last_stats = .{};
    }

    pub fn beginStagingPass(self: *Reconciler) void {
        self.staging_count = 0;
        self.staging_overflowed = false;
        @memset(&self.staging_buckets, EmptySlot);
        for (self.seen_touched[0..self.seen_touched_len]) |slot| {
            self.seen_keys[slot] = 0;
            self.seen_counts[slot] = 0;
        }
        self.seen_touched_len = 0;
    }

    fn mixWid(wid: u64, salt: u64) u64 {
        var x = wid ^ (salt *% 0x9e3779b97f4a7c15);
        x = (x ^ (x >> 30)) *% 0xbf58476d1ce4e5b9;
        x = (x ^ (x >> 27)) *% 0x94d049bb133111eb;
        const out = x ^ (x >> 31);
        return if (out == 0) 1 else out;
    }

    fn nextUniqueStagingWid(self: *Reconciler, base_wid_in: u64) u64 {
        const base_wid: u64 = if (base_wid_in == 0) 1 else base_wid_in;
        const mask = BucketCount - 1;
        var slot: usize = @intCast(base_wid & mask);
        var occ: u16 = 0;
        var probes: usize = 0;
        while (probes < BucketCount) : (probes += 1) {
            const k = self.seen_keys[slot];
            if (k == 0) {
                self.seen_keys[slot] = base_wid;
                self.seen_counts[slot] = 1;
                if (self.seen_touched_len < MaxTrackedWidgets) {
                    self.seen_touched[self.seen_touched_len] = @intCast(slot);
                    self.seen_touched_len += 1;
                }
                occ = 0;
                break;
            }
            if (k == base_wid) {
                occ = self.seen_counts[slot];
                self.seen_counts[slot] = occ +| 1;
                break;
            }
            slot = (slot + 1) & mask;
        }

        var candidate = if (occ == 0) base_wid else mixWid(base_wid, @as(u64, occ));
        var salt: u64 = occ;
        while (self.findBucketIndex(&self.staging_buckets, &self.staging, candidate) != null) {
            salt +%= 1;
            candidate = mixWid(base_wid, salt + 0x10000);
        }
        return candidate;
    }

    fn findBucketIndex(
        _: *const Reconciler,
        buckets: *const [BucketCount]u16,
        entries: *const [MaxTrackedWidgets]WidgetCommitEntry,
        wid: u64,
    ) ?usize {
        const mask = BucketCount - 1;
        var slot: usize = @intCast(wid & mask);
        var probes: usize = 0;
        while (probes < BucketCount) : (probes += 1) {
            const idx = buckets[slot];
            if (idx == EmptySlot) return null;
            if (entries[idx].wid == wid) return idx;
            slot = (slot + 1) & mask;
        }
        return null;
    }

    fn insertStagingBucket(self: *Reconciler, wid: u64, entry_idx: u16) void {
        const mask = BucketCount - 1;
        var slot: usize = @intCast(wid & mask);
        var probes: usize = 0;
        while (probes < BucketCount) : (probes += 1) {
            if (self.staging_buckets[slot] == EmptySlot) {
                self.staging_buckets[slot] = entry_idx;
                return;
            }
            slot = (slot + 1) & mask;
        }
    }

    pub fn recordWidget(
        self: *Reconciler,
        base_wid: u64,
        bounds: c.sk_rect_t,
        clip_rect: c.sk_rect_t,
        visual_hash: u64,
        z_order: u32,
    ) void {
        if (self.staging_count >= MaxTrackedWidgets) {
            self.staging_overflowed = true;
            return;
        }
        const effective_wid = self.nextUniqueStagingWid(base_wid);
        const idx: u16 = @intCast(self.staging_count);
        self.staging[idx] = .{
            .wid = effective_wid,
            .bounds = bounds,
            .clip_rect = clip_rect,
            .visual_hash = visual_hash,
            .z_order = z_order,
            .paint_seq = idx,
        };
        self.insertStagingBucket(effective_wid, idx);
        self.staging_count += 1;
    }

    fn dirtyVisibleEntry(
        self: *const Reconciler,
        uic: anytype,
        bounds: c.sk_rect_t,
        clip_rect: c.sk_rect_t,
        root_rect: c.sk_rect_t,
    ) void {
        const vis = intersectRect(bounds, clip_rect);
        if (vis.right <= vis.left or vis.bottom <= vis.top) return;
        const expanded = Rect.outset(vis, self.aa_pad, self.aa_pad);
        const snapped = snapDamageToPixelGrid(expanded, root_rect);
        if (snapped.right > snapped.left and snapped.bottom > snapped.top) {
            uic.markDirty(snapped);
        }
    }

    pub fn commitStagingAndDiff(
        self: *Reconciler,
        uic: anytype,
        root_rect: c.sk_rect_t,
    ) ReconcilerStats {
        var stats = ReconcilerStats{
            .tracked_count = @intCast(self.staging_count),
            .overflowed = self.staging_overflowed,
        };

        const root_w = root_rect.right - root_rect.left;
        const root_h = root_rect.bottom - root_rect.top;
        const root_resized = (@abs(root_w - self.last_root_w) > 0.25) or
            (@abs(root_h - self.last_root_h) > 0.25);

        if (!self.has_committed_frame or self.staging_overflowed or root_resized) {
            stats.added_count = @intCast(self.staging_count);
            uic.invalidateWindow();
            self.commitStagingBuffer(root_w, root_h);
            return stats;
        }

        if (self.committed_count > 0) {
            @memset(self.committed_matched[0..self.committed_count], false);
        }

        for (self.staging[0..self.staging_count]) |s_ent| {
            if (self.findBucketIndex(&self.committed_buckets, &self.committed, s_ent.wid)) |c_idx| {
                self.committed_matched[c_idx] = true;
                const c_ent = self.committed[c_idx];

                const geom_changed = !rectsApproxEql(s_ent.bounds, c_ent.bounds) or
                    !rectsApproxEql(s_ent.clip_rect, c_ent.clip_rect);
                const hash_changed = s_ent.visual_hash != c_ent.visual_hash;
                const z_changed = s_ent.z_order != c_ent.z_order;

                if (geom_changed or hash_changed or z_changed) {
                    if (geom_changed) stats.moved_count += 1;
                    if (hash_changed) stats.updated_count += 1;
                    if (z_changed) stats.reordered_count += 1;
                    self.dirtyVisibleEntry(uic, c_ent.bounds, c_ent.clip_rect, root_rect);
                    self.dirtyVisibleEntry(uic, s_ent.bounds, s_ent.clip_rect, root_rect);
                }
            } else {
                stats.added_count += 1;
                self.dirtyVisibleEntry(uic, s_ent.bounds, s_ent.clip_rect, root_rect);
            }
        }

        for (0..self.committed_count) |c_idx| {
            if (!self.committed_matched[c_idx]) {
                stats.removed_count += 1;
                const c_ent = self.committed[c_idx];
                self.dirtyVisibleEntry(uic, c_ent.bounds, c_ent.clip_rect, root_rect);
            }
        }

        self.commitStagingBuffer(root_w, root_h);
        return stats;
    }

    fn commitStagingBuffer(self: *Reconciler, root_w: f32, root_h: f32) void {
        if (self.staging_count > 0) {
            @memcpy(self.committed[0..self.staging_count], self.staging[0..self.staging_count]);
        }
        self.committed_count = self.staging_count;
        @memcpy(&self.committed_buckets, &self.staging_buckets);
        self.has_committed_frame = true;
        self.last_root_w = root_w;
        self.last_root_h = root_h;
    }
};

fn callBuildFn(comptime buildFn: anytype, state: anytype, ctx: *PlatformContext) void {
    const fn_info = @typeInfo(@TypeOf(buildFn)).@"fn";
    if (fn_info.param_types.len == 1) {
        buildFn(state);
    } else {
        buildFn(state, ctx);
    }
}

/// Runs a 2-phase UI frame enhanced with deterministic `Pass.input` settle re-passes
/// and retained `Reconciler` geometry/visual-hash diffing.
pub fn runSettledTwoPhaseFrame(
    uic: anytype,
    ctx: *PlatformContext,
    frame_arena: *std.heap.ArenaAllocator,
    reconciler: *Reconciler,
    show_dirty_overlay: bool,
    state: anytype,
    comptime buildFn: anytype,
) bool {
    const has_canvas = (ctx.canvas != null);
    if (!has_canvas and uic.backend_mode != .native and uic.custom_painter == null and ctx.host_sync_native_widgets == null) {
        return false;
    }
    const canvas = skia.Canvas{ .ptr = ctx.canvas orelse @ptrFromInt(16) };

    _ = frame_arena.reset(.retain_capacity);
    ctx.needs_continuous_redraw = false;

    uic.platform_ctx = ctx;
    uic.has_canvas = has_canvas;
    uic.reconciler = reconciler;
    defer uic.reconciler = null;

    const win_rect = skia.Rect.xywh(0, 0, ctx.width, ctx.height);
    const excl_type_hash = comptime platform.computeTypeHash(Reconciler);

    ctx.resetFrameSubphaseStats();
    ctx.beginWatchdogPhase(.pass_input);
    defer if (ctx.watchdog_phase != 0) {
        _ = ctx.endWatchdogPhase();
    };
    const t_input_start = platform.objc.getMonotonicNs();
    const paused_ns_start = ctx.watchdog_paused_ns;

    ctx.setWatchdogSubphase("reconciler:state_digest");
    var prev_digest: u64 = if (ctx.stateEntryCount() > 0) ctx.stateStoreDigestExcluding(excl_type_hash) else 0;
    ctx.setWatchdogSubphase("");
    var prev_gen = uic.state_generation;

    // Pass.input #1: process inputs, accumulate initial damage, stage widgets
    uic.settle_requested = false;
    uic.in_settle_pass = false;
    reconciler.beginStagingPass();
    uic.beginPass(
        .input,
        frame_arena.allocator(),
        canvas,
        win_rect,
        ctx.mouse_x,
        ctx.mouse_y,
        ctx.mouse_down,
        ctx.mouse_pressed,
        ctx.mouse_released,
    );
    callBuildFn(buildFn, state, ctx);
    uic.endPass();

    var settle_passes: u8 = 1;
    ctx.setWatchdogSubphase("reconciler:state_digest");
    var cur_digest: u64 = if (ctx.stateEntryCount() > 0) ctx.stateStoreDigestExcluding(excl_type_hash) else 0;
    ctx.setWatchdogSubphase("");
    var need_settle = uic.settle_requested or (uic.state_generation != prev_gen) or (cur_digest != prev_digest);

    // Optional Pass.input #2..MaxSettlePasses when Pass #1 mutated layout/scroll/state mid-frame.
    while (need_settle and settle_passes < MaxSettlePasses) {
        const saved_dirty_rect = uic.dirty_rect;
        const saved_damage_list = uic.damage_list;
        const saved_animating = uic.animating_this_frame;
        const saved_prev_hot_id = uic.prev_hot_id;
        const saved_prev_active_id = uic.prev_active_id;
        const saved_prev_dropdown = uic.prev_dropdown_overlay_rect;
        const saved_retained_overlay_count = uic.retained_overlay_count;
        const saved_retained_overlays = uic.retained_overlay_rects;

        prev_digest = cur_digest;
        prev_gen = uic.state_generation;
        uic.settle_requested = false;
        uic.in_settle_pass = true;
        reconciler.beginStagingPass();

        uic.beginPass(
            .input,
            frame_arena.allocator(),
            canvas,
            win_rect,
            ctx.mouse_x,
            ctx.mouse_y,
            ctx.mouse_down,
            false,
            false,
        );
        // Zero one-shot inputs that beginPass re-copied from PlatformContext so clicks/keys/wheels never double-fire.
        uic.key_events = &.{};
        uic.text_input = "";
        uic.scroll_dx = 0;
        uic.scroll_dy = 0;
        uic.magnify_delta = 0;
        uic.mouse_pressed = false;
        uic.mouse_released = false;
        uic.right_mouse_pressed = false;
        uic.right_mouse_released = false;

        // Preserve Pass #1 damage history & previous-frame interaction baselines.
        uic.prev_hot_id = saved_prev_hot_id;
        uic.prev_active_id = saved_prev_active_id;
        uic.prev_dropdown_overlay_rect = saved_prev_dropdown;
        if (saved_prev_dropdown) |prev_ov| {
            uic.markDirty(Rect.outset(prev_ov, 8.0, 8.0));
        }
        uic.retained_overlay_count = saved_retained_overlay_count;
        uic.retained_overlay_rects = saved_retained_overlays;
        if (saved_damage_list.len > 0) {
            for (saved_damage_list.rects[0..saved_damage_list.len]) |sd| {
                uic.damage_list.add(sd);
                uic.dirty_rect = if (uic.dirty_rect) |d| Rect.unionRect(d, sd) else sd;
            }
        } else if (saved_dirty_rect) |sd| {
            uic.damage_list.add(sd);
            uic.dirty_rect = if (uic.dirty_rect) |d| Rect.unionRect(d, sd) else sd;
        }

        callBuildFn(buildFn, state, ctx);
        uic.endPass();

        if (!uic.settle_requested and saved_animating) {
            // Preserve true animation requests (timers/drags) while letting settled scroll clamps stay quiet.
            if (uic.active_id != 0 and ctx.mouse_down) {
                uic.animating_this_frame = true;
            }
        }

        settle_passes += 1;
        ctx.setWatchdogSubphase("reconciler:state_digest");
        cur_digest = if (ctx.stateEntryCount() > 0) ctx.stateStoreDigestExcluding(excl_type_hash) else 0;
        ctx.setWatchdogSubphase("");
        need_settle = uic.settle_requested or (uic.state_generation != prev_gen) or (cur_digest != prev_digest);
    }
    uic.in_settle_pass = false;

    if (uic.animating_this_frame) {
        ctx.needs_continuous_redraw = true;
    }

    ctx.setWatchdogSubphase("reconciler:commit_diff");
    var stats = reconciler.commitStagingAndDiff(uic, win_rect);
    ctx.setWatchdogSubphase("");
    stats.settle_passes = settle_passes;

    if (ctx.force_full_redraw) {
        uic.invalidateWindow();
        ctx.force_full_redraw = false;
    }

    snapContextDamageToPixelGrid(uic, win_rect);

    const t_input_end = platform.objc.getMonotonicNs();
    const paused_delta = ctx.watchdog_paused_ns -% paused_ns_start;
    const net_input_ns = (t_input_end -| t_input_start) -| paused_delta;
    ctx.phase_input_us = @intCast(net_input_ns / 1000);
    _ = ctx.endWatchdogPhase();

    const raw_dmg = uic.dirty_rect orelse {
        const synced = uic.syncNativeWidgetsToHost();
        stats.frame_painted = synced;
        stats.dirty_rect_count = 0;
        stats.dirty_pct = 0.0;
        reconciler.last_stats = stats;
        return synced;
    };

    const dmg = c.sk_rect_t{
        .left = @max(0.0, raw_dmg.left),
        .top = @max(0.0, raw_dmg.top),
        .right = @min(ctx.width, raw_dmg.right),
        .bottom = @min(ctx.height, raw_dmg.bottom),
    };
    if (dmg.right <= dmg.left or dmg.bottom <= dmg.top) {
        const synced = uic.syncNativeWidgetsToHost();
        stats.frame_painted = synced;
        stats.dirty_rect_count = 0;
        stats.dirty_pct = 0.0;
        reconciler.last_stats = stats;
        return synced;
    }

    const total_area = @max(1.0, Rect.area(win_rect));
    const dirty_pct = (@min(total_area, uic.dirtyArea()) / total_area) * 100.0;
    ctx.show_dirty_overlay = show_dirty_overlay and (dirty_pct < 99.0);
    ctx.last_dirty_rect = dmg;

    if (!has_canvas and uic.custom_painter == null) {
        _ = uic.syncNativeWidgetsToHost();
        stats.dirty_rect_count = @intCast(uic.damage_list.len);
        stats.dirty_pct = dirty_pct;
        stats.frame_painted = true;
        reconciler.last_stats = stats;
        return true;
    }

    stats.dirty_rect_count = @intCast(uic.damage_list.len);
    stats.dirty_pct = dirty_pct;
    stats.frame_painted = true;

    // Pass.paint: Hardware/software scissor-clipped repaint over the damaged pixel-snapped regions.
    ctx.beginWatchdogPhase(.pass_paint);
    const t_paint_start = platform.objc.getMonotonicNs();
    if (has_canvas) {
        _ = canvas.save();
        uic.clipCanvasToDamage(dmg);
        canvas.clear(uic.theme.bg_canvas);
    } else if (uic.custom_painter) |cp| {
        _ = cp.save();
        cp.clipRect(dmg);
        cp.clear(uic.theme.bg_canvas);
    }
    defer {
        if (has_canvas) {
            canvas.restore();
        } else if (uic.custom_painter) |cp| {
            cp.restore();
        }
    }

    uic.clip_damage = dmg;
    uic.beginPass(
        .paint,
        frame_arena.allocator(),
        canvas,
        win_rect,
        ctx.mouse_x,
        ctx.mouse_y,
        ctx.mouse_down,
        ctx.mouse_pressed,
        ctx.mouse_released,
    );
    callBuildFn(buildFn, state, ctx);
    uic.endPass();
    _ = uic.syncNativeWidgetsToHost();
    const t_paint_end = platform.objc.getMonotonicNs();
    ctx.phase_paint_us = @intCast((t_paint_end - t_paint_start) / 1000);
    _ = ctx.endWatchdogPhase();

    reconciler.last_stats = stats;

    const tc_stats = uic.getTextCacheStats();
    ctx.text_cache_lookups = tc_stats.lookups;
    ctx.text_cache_hits = tc_stats.hits;
    ctx.text_cache_misses = tc_stats.misses;
    ctx.text_cache_evictions = tc_stats.evictions;

    return true;
}

/// Comptime generator that exports the standard hot-reload C-ABI plugin symbols
/// backed by `runSettledTwoPhaseFrame`.
/// If `StateType` defines a `.reconciler: Reconciler` field it is used directly; otherwise
/// a host-managed `Reconciler` stored in `StateStore` (`__reconciler`) is used automatically.
pub fn exportReconciledPlugin(
    comptime StateType: type,
    comptime snapshot_field: []const u8,
    comptime state_version: u64,
    comptime buildFn: anytype,
) void {
    const SnapshotType = @FieldType(StateType, snapshot_field);

    const Hooks = struct {
        fn getReconciler(state: *StateType, ctx: *PlatformContext) *Reconciler {
            if (@hasField(StateType, "reconciler")) {
                return &state.reconciler;
            }
            ctx.pushScope("__app_runner");
            defer ctx.popScope();
            return ctx.useState(Reconciler, "__reconciler", .{});
        }

        fn initStateOnly(ctx: *PlatformContext) ?*StateType {
            const state = std.heap.c_allocator.create(StateType) catch return null;
            state.* = .{
                .frame_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator),
                .fonts = undefined,
                .ui_ctx = undefined,
            };
            if (@hasDecl(StateType, "init")) {
                state.init(ctx);
            } else {
                state.initResources(ctx);
            }
            if (@hasField(StateType, "reconciler")) {
                state.reconciler.reset();
            }

            ctx.state = state;
            ctx.state_size = @sizeOf(StateType);
            ctx.state_version = state_version;
            ctx.force_full_redraw = true;
            return state;
        }

        fn app_init(ctx: *PlatformContext) callconv(.c) void {
            const state = initStateOnly(ctx) orelse return;
            ctx.saveSnapshotJson(std.heap.c_allocator, @field(state, snapshot_field)) catch {};
        }

        fn app_before_reload(ctx: *PlatformContext) callconv(.c) void {
            const ptr = ctx.state orelse return;
            const state: *StateType = @ptrCast(@alignCast(ptr));
            if (ctx.state_store != null and ctx.host_use_state_raw != null) {
                ctx.pushScope("__app_runner");
                defer ctx.popScope();
                ctx.useState(root.WidgetId, "focused_id", 0).* = state.ui_ctx.focused_id;
            }
            if (@hasDecl(StateType, "onBeforeReload")) {
                const fn_info = @typeInfo(@TypeOf(StateType.onBeforeReload)).@"fn";
                if (fn_info.param_types.len == 1) {
                    state.onBeforeReload();
                } else {
                    state.onBeforeReload(ctx);
                }
            }
            ctx.saveSnapshotJson(std.heap.c_allocator, @field(state, snapshot_field)) catch {};
            if (@hasDecl(StateType, "deinit")) {
                state.deinit();
            } else {
                state.deinitResources();
            }
            std.heap.c_allocator.destroy(state);
            ctx.state = null;
        }

        fn app_on_reload(ctx: *PlatformContext) callconv(.c) void {
            if (ctx.state == null) {
                _ = initStateOnly(ctx);
            }
            if (ctx.state) |ptr| {
                const state: *StateType = @ptrCast(@alignCast(ptr));
                if (ctx.loadSnapshotJson(SnapshotType, std.heap.c_allocator)) |restored| {
                    @field(state, snapshot_field) = restored;
                }
                if (ctx.state_store != null and ctx.host_use_state_raw != null) {
                    ctx.pushScope("__app_runner");
                    defer ctx.popScope();
                    const saved_focus = ctx.useState(root.WidgetId, "focused_id", 0).*;
                    if (saved_focus != 0) {
                        state.ui_ctx.focused_id = saved_focus;
                    }
                    if (!@hasField(StateType, "reconciler")) {
                        ctx.useState(Reconciler, "__reconciler", .{}).reset();
                    }
                }
                if (@hasField(StateType, "reconciler")) {
                    state.reconciler.reset();
                }
                if (@hasDecl(StateType, "onAfterReload")) {
                    state.onAfterReload();
                }
                ctx.saveSnapshotJson(std.heap.c_allocator, @field(state, snapshot_field)) catch {};
            }
            ctx.force_full_redraw = true;
        }

        fn app_deinit(ctx: *PlatformContext) callconv(.c) void {
            const ptr = ctx.state orelse return;
            const state: *StateType = @ptrCast(@alignCast(ptr));
            if (@hasDecl(StateType, "deinit")) {
                state.deinit();
            } else {
                state.deinitResources();
            }
            std.heap.c_allocator.destroy(state);
            ctx.state = null;
        }

        fn app_tick(ctx: *PlatformContext) callconv(.c) bool {
            const state_ptr = ctx.state orelse return false;
            const state: *StateType = @ptrCast(@alignCast(state_ptr));
            const rec = getReconciler(state, ctx);
            const painted = runSettledTwoPhaseFrame(
                &state.ui_ctx,
                ctx,
                &state.frame_arena,
                rec,
                @field(state, snapshot_field).show_dirty_overlay,
                state,
                buildFn,
            );
            if (painted and (ctx.frame_count % 60 == 59)) {
                ctx.saveSnapshotJson(std.heap.c_allocator, @field(state, snapshot_field)) catch {};
            }
            return painted;
        }

        fn app_dump_crash_recovery(ctx: *PlatformContext, dir_ptr: [*]const u8, dir_len: usize) callconv(.c) usize {
            const ptr = ctx.state orelse return 0;
            const state: *StateType = @ptrCast(@alignCast(ptr));
            if (@hasDecl(StateType, "dumpCrashRecovery")) {
                return state.dumpCrashRecovery(dir_ptr[0..dir_len]);
            }
            return 0;
        }
    };

    @export(&Hooks.app_init, .{ .name = "app_init", .linkage = .strong });
    @export(&Hooks.app_before_reload, .{ .name = "app_before_reload", .linkage = .strong });
    @export(&Hooks.app_on_reload, .{ .name = "app_on_reload", .linkage = .strong });
    @export(&Hooks.app_deinit, .{ .name = "app_deinit", .linkage = .strong });
    @export(&Hooks.app_tick, .{ .name = "app_tick", .linkage = .strong });
    @export(&Hooks.app_dump_crash_recovery, .{ .name = "app_dump_crash_recovery", .linkage = .strong });
}

test "hashValueFields skips struct padding and distinguishes scalar/slice/enum changes" {
    const Padded = struct {
        flag: bool,
        value: u64,
        label: []const u8,
        color: u32,
        neg_zero: f32 = 0.0,
    };

    var a_buf: [@sizeOf(Padded)]u8 = @splat(0xAA);
    var b_buf: [@sizeOf(Padded)]u8 = @splat(0x55);
    const pa: *Padded = @ptrCast(@alignCast(&a_buf));
    const pb: *Padded = @ptrCast(@alignCast(&b_buf));

    pa.* = .{ .flag = true, .value = 42, .label = "main.zig", .color = 0xFF112233, .neg_zero = 0.0 };
    pb.* = .{ .flag = true, .value = 42, .label = "main.zig", .color = 0xFF112233, .neg_zero = -0.0 };

    // Ensure raw padding bytes still differ while structural field hash matches cleanly.
    try std.testing.expectEqual(hashValueFields(pa.*), hashValueFields(pb.*));

    pb.label = "main.zag";
    try std.testing.expect(hashValueFields(pa.*) != hashValueFields(pb.*));
}

test "Reconciler tracks add, remove, move, visual update, z-order, duplicate IDs, and overflow" {
    const win_rect = Rect.xywh(0, 0, 800, 600);
    const FakeUic = struct {
        damage_list: @import("damage.zig").DamageList = .{},
        dirty_rect: ?c.sk_rect_t = null,
        invalidated: bool = false,

        pub fn markDirty(self: *@This(), rect: c.sk_rect_t) void {
            if (rect.right <= rect.left or rect.bottom <= rect.top) return;
            self.dirty_rect = if (self.dirty_rect) |d| Rect.unionRect(d, rect) else rect;
            self.damage_list.add(rect);
        }

        pub fn invalidateWindow(self: *@This()) void {
            const full_r = Rect.xywh(0, 0, 800, 600);
            self.invalidated = true;
            self.dirty_rect = full_r;
            self.damage_list.clear();
            self.damage_list.add(full_r);
        }
    };

    var rec = try std.testing.allocator.create(Reconciler);
    defer std.testing.allocator.destroy(rec);
    rec.* = .{};

    // Frame 1: first frame invalidates window and commits two widgets (including duplicate ID disambiguation)
    var fake = FakeUic{};
    rec.beginStagingPass();
    rec.recordWidget(100, Rect.xywh(10, 10, 80, 24), win_rect, 111, 0);
    rec.recordWidget(100, Rect.xywh(10, 40, 80, 24), win_rect, 222, 0);
    const s1 = rec.commitStagingAndDiff(&fake, win_rect);
    try std.testing.expect(fake.invalidated);
    try std.testing.expectEqual(@as(u32, 2), s1.added_count);
    try std.testing.expectEqual(@as(u32, 2), s1.tracked_count);

    // Frame 2: idle frame produces zero dirty rects
    fake = .{};
    rec.beginStagingPass();
    rec.recordWidget(100, Rect.xywh(10, 10, 80, 24), win_rect, 111, 0);
    rec.recordWidget(100, Rect.xywh(10, 40, 80, 24), win_rect, 222, 0);
    const s2 = rec.commitStagingAndDiff(&fake, win_rect);
    try std.testing.expect(!fake.invalidated);
    try std.testing.expectEqual(@as(?c.sk_rect_t, null), fake.dirty_rect);
    try std.testing.expectEqual(@as(u32, 0), s2.added_count + s2.removed_count + s2.updated_count + s2.moved_count);

    // Frame 3: second duplicate moves, z-order changes on first, third added
    fake = .{};
    rec.beginStagingPass();
    rec.recordWidget(100, Rect.xywh(10, 10, 80, 24), win_rect, 111, 1);
    rec.recordWidget(100, Rect.xywh(200, 300, 90, 28), win_rect, 333, 0);
    rec.recordWidget(200, Rect.xywh(400, 400, 50, 20), win_rect, 444, 0);
    const s3 = rec.commitStagingAndDiff(&fake, win_rect);
    try std.testing.expectEqual(@as(u32, 1), s3.reordered_count);
    try std.testing.expectEqual(@as(u32, 1), s3.moved_count);
    try std.testing.expectEqual(@as(u32, 1), s3.updated_count);
    try std.testing.expectEqual(@as(u32, 1), s3.added_count);
    try std.testing.expect(fake.dirty_rect != null);

    // Frame 4: removing widget 200 dirties its old bounds
    fake = .{};
    rec.beginStagingPass();
    rec.recordWidget(100, Rect.xywh(10, 10, 80, 24), win_rect, 111, 1);
    rec.recordWidget(100, Rect.xywh(200, 300, 90, 28), win_rect, 333, 0);
    const s4 = rec.commitStagingAndDiff(&fake, win_rect);
    try std.testing.expectEqual(@as(u32, 1), s4.removed_count);
    try std.testing.expect(fake.damage_list.intersects(Rect.xywh(405, 405, 10, 10)));
    try std.testing.expect(!fake.damage_list.intersects(Rect.xywh(205, 305, 10, 10)));

    // Frame 5: capacity overflow triggers full invalidate cleanly
    fake = .{};
    rec.beginStagingPass();
    for (0..MaxTrackedWidgets + 5) |i| {
        rec.recordWidget(@as(u64, i) + 1, Rect.xywh(0, 0, 10, 10), win_rect, 1, 0);
    }
    const s5 = rec.commitStagingAndDiff(&fake, win_rect);
    try std.testing.expect(s5.overflowed);
    try std.testing.expect(fake.invalidated);
}

test "runSettledTwoPhaseFrame performs same-frame settle re-pass on downstream mutation and skips idle GPU work" {
    const surface = try skia.Surface.initRasterN32Premul(480, 320);
    defer surface.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();

    var pctx = PlatformContext{ .width = 480.0, .height = 320.0 };
    pctx.bindHostStores(&store, &snap);
    pctx.canvas = surface.canvas().ptr;

    var fonts = app_runner.FontSet.init(&pctx, .{});
    defer fonts.deinit();
    var frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame_arena.deinit();

    var uic = fonts.initContext(frame_arena.allocator(), &pctx);
    defer uic.deinit();

    const rec = try std.testing.allocator.create(Reconciler);
    defer std.testing.allocator.destroy(rec);
    rec.* = .{};

    const DemoState = struct {
        expanded: bool = false,
        saw_expanded_upstream_in_paint: bool = false,
        banner_clicks: u32 = 0,
    };
    var st = DemoState{};

    const View = struct {
        fn build(s: *DemoState, ctx: *PlatformContext, ui_ctx: *root.Context) void {
            _ = ctx;
            // Upstream badge rendered BEFORE the toggle button!
            ui_ctx.badge(if (s.expanded) "OPEN" else "SHUT", 0xFF223344, 0xFFFFFFFF);
            if (ui_ctx.pass == .paint) {
                s.saw_expanded_upstream_in_paint = s.expanded;
            }
            if (ui_ctx.btn("Toggle##btn", .{})) {
                s.expanded = !s.expanded;
                s.banner_clicks += 1;
            }
        }
    };
    // Wrap build via a small adapter holding &uic
    const Holder = struct {
        st: *DemoState,
        uic: *root.Context,
        fn buildFn(h: *@This(), ctx: *PlatformContext) void {
            View.build(h.st, ctx, h.uic);
        }
    };
    var holder = Holder{ .st = &st, .uic = &uic };

    // Frame 1: initial full render
    try std.testing.expect(runSettledTwoPhaseFrame(&uic, &pctx, &frame_arena, rec, false, &holder, Holder.buildFn));
    try std.testing.expectEqual(@as(u8, 1), rec.last_stats.settle_passes);
    try std.testing.expect(!st.saw_expanded_upstream_in_paint);

    // Frame 2: idle frame -> early exit, zero GPU work
    try std.testing.expect(!runSettledTwoPhaseFrame(&uic, &pctx, &frame_arena, rec, false, &holder, Holder.buildFn));
    try std.testing.expect(!rec.last_stats.frame_painted);

    // Frame 3: press & release over the "Toggle" button (around y=28..60). Determine button bounds from staging.
    var btn_rect: ?c.sk_rect_t = null;
    const btn_wid = uic.resolveIdAndLabel("Toggle##btn").wid;
    for (rec.committed[0..rec.committed_count]) |entry| {
        if (entry.wid == btn_wid) {
            btn_rect = entry.bounds;
            break;
        }
    }
    try std.testing.expect(btn_rect != null);
    const br = btn_rect.?;
    pctx.mouse_x = (br.left + br.right) * 0.5;
    pctx.mouse_y = (br.top + br.bottom) * 0.5;
    pctx.mouse_down = true;
    pctx.mouse_pressed = true;
    _ = runSettledTwoPhaseFrame(&uic, &pctx, &frame_arena, rec, false, &holder, Holder.buildFn);

    pctx.mouse_down = false;
    pctx.mouse_pressed = false;
    pctx.mouse_released = true;
    const painted_click = runSettledTwoPhaseFrame(&uic, &pctx, &frame_arena, rec, false, &holder, Holder.buildFn);
    try std.testing.expect(painted_click);
    try std.testing.expectEqual(@as(u32, 1), st.banner_clicks);
    try std.testing.expect(st.expanded);
    try std.testing.expect(st.saw_expanded_upstream_in_paint);
    try std.testing.expectEqual(@as(u8, 2), rec.last_stats.settle_passes);
    try std.testing.expect(rec.last_stats.updated_count >= 1);
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);

    // Frame 4: release mouse idle -> 0% idle frame!
    pctx.mouse_released = false;
    pctx.mouse_x = 0;
    pctx.mouse_y = 0;
    _ = runSettledTwoPhaseFrame(&uic, &pctx, &frame_arena, rec, false, &holder, Holder.buildFn); // hover off clears button hover
    try std.testing.expect(!runSettledTwoPhaseFrame(&uic, &pctx, &frame_arena, rec, false, &holder, Holder.buildFn));
}
