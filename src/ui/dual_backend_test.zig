//! Two-phase determinism, UX parity, native widget reconciliation, airspace fallback,
//! custom Painter abstraction, and headless PNG export tests across `.skia`, `.native`, and `.hybrid`.

const std = @import("std");
const graphics = @import("graphics");
const skia = @import("skia");
const platform = @import("platform");
const ui = @import("root.zig");
const reconciler_mod = @import("reconciler.zig");

const DemoState = struct {
    clicks: u32 = 0,
    enabled: bool = false,
    gain: f32 = 0.25,
    mode_idx: usize = 0,
    query_buf: [64]u8 = @splat(0),
    query_len: usize = 0,
    show_modal: bool = false,

    fn build(self: *DemoState, ctx: *platform.PlatformContext, uic: *ui.Context) void {
        _ = ctx;
        var col = uic.column(.{ .preset = .panel_card, .w = .pixels(320), .h = .pixels(360) });
        defer col.end();
        uic.heading("Dual Backend");
        uic.label(uic.fmt("Clicks: {d}", .{self.clicks}), null);
        if (uic.btn("Increment##demo_inc", .{ .variant = .primary })) {
            self.clicks += 1;
        }
        _ = uic.checkbox("Enable Feature##demo_chk", &self.enabled);
        _ = uic.sliderFloat("Gain##demo_gain", &self.gain, 0.0, 1.0);
        _ = uic.selectOption("Mode##demo_mode", &self.mode_idx, &.{ "Fast", "Balanced", "Quality" });
        _ = uic.textField("Query##demo_query", &self.query_buf, &self.query_len, "Search...", .fill);

        if (self.show_modal) {
            var ov = uic.overlayBox(graphics.Rect.xywh(0, 0, 320, 360), .{
                .bg_color = uic.theme.bg_card,
                .border_color = uic.theme.accent,
                .border_width = 1.0,
            });
            defer ov.end();
            uic.label("Modal Overlay", null);
        }
    }
};

test "dual backend: identical layout geometry across skia, native, and hybrid modes" {
    const surface = try skia.Surface.initRasterN32Premul(400, 420);
    defer surface.deinit();

    // 1. Skia mode with Reconciler
    var store_skia = platform.StateStore.init(std.testing.allocator);
    defer store_skia.deinit();
    var snap_skia = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap_skia.deinit();
    var pctx_skia = platform.PlatformContext{ .width = 400, .height = 420, .backend_mode = .skia };
    pctx_skia.bindHostStores(&store_skia, &snap_skia);
    pctx_skia.canvas = surface.canvas().ptr;

    var fonts_skia = ui.FontSet.init(&pctx_skia, .{});
    defer fonts_skia.deinit();
    var arena_skia = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_skia.deinit();
    var uic_skia = fonts_skia.initContext(arena_skia.allocator(), &pctx_skia);
    defer uic_skia.deinit();
    const rec_skia = try std.testing.allocator.create(ui.Reconciler);
    defer std.testing.allocator.destroy(rec_skia);
    rec_skia.* = .{};

    var st_skia = DemoState{};
    const H = struct {
        st: *DemoState,
        uic: *ui.Context,
        fn build(h: *@This(), c: *platform.PlatformContext) void {
            h.st.build(c, h.uic);
        }
    };
    var h_skia = H{ .st = &st_skia, .uic = &uic_skia };
    try std.testing.expect(reconciler_mod.runSettledTwoPhaseFrame(&uic_skia, &pctx_skia, &arena_skia, rec_skia, false, &h_skia, H.build));

    // 2. Native mode (no Skia canvas, HeadlessNativeBackend)
    var hb = platform.HeadlessNativeBackend.init(std.testing.allocator);
    defer hb.deinit();
    var iface = hb.backend();
    var store_nat = platform.StateStore.init(std.testing.allocator);
    defer store_nat.deinit();
    var snap_nat = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap_nat.deinit();
    var pctx_nat = platform.PlatformContext{ .width = 400, .height = 420, .backend_mode = .native };
    pctx_nat.bindHostStores(&store_nat, &snap_nat);
    pctx_nat.bindNativeBackend(&iface);

    var arena_nat = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_nat.deinit();
    var uic_nat = ui.Context.initNative(arena_nat.allocator(), &pctx_nat, .{});
    defer uic_nat.deinit();
    const rec_nat = try std.testing.allocator.create(ui.Reconciler);
    defer std.testing.allocator.destroy(rec_nat);
    rec_nat.* = .{};

    var st_nat = DemoState{};
    var h_nat = H{ .st = &st_nat, .uic = &uic_nat };
    _ = reconciler_mod.runSettledTwoPhaseFrame(&uic_nat, &pctx_nat, &arena_nat, rec_nat, false, &h_nat, H.build);

    // Compare button & slider bounds between Skia reconciler and HeadlessNativeBackend
    const btn_wid = uic_nat.resolveIdAndLabel("Increment##demo_inc").wid;
    const chk_wid = uic_nat.resolveIdAndLabel("Enable Feature##demo_chk").wid;
    const sld_wid = uic_nat.resolveIdAndLabel("Gain##demo_gain").wid;
    const tf_wid = uic_nat.resolveIdAndLabel("Query##demo_query").wid;

    var skia_btn_bounds: ?graphics.RectData = null;
    for (rec_skia.committed[0..rec_skia.committed_count]) |e| {
        if (e.wid == btn_wid) {
            skia_btn_bounds = e.bounds;
            break;
        }
    }
    const nat_btn = hb.findWidget(btn_wid).?;
    try std.testing.expect(skia_btn_bounds != null);
    try std.testing.expectApproxEqAbs(skia_btn_bounds.?.left, nat_btn.desc.bounds.left, 0.01);
    try std.testing.expectApproxEqAbs(skia_btn_bounds.?.top, nat_btn.desc.bounds.top, 0.01);
    try std.testing.expectApproxEqAbs(skia_btn_bounds.?.right, nat_btn.desc.bounds.right, 0.01);
    try std.testing.expectApproxEqAbs(skia_btn_bounds.?.bottom, nat_btn.desc.bounds.bottom, 0.01);

    // Verify native widgets mounted cleanly (panel + heading + label + button + toggle + slider + dropdown + text_field = 8)
    try std.testing.expectEqual(@as(usize, 8), hb.widgetCount());
    try std.testing.expectEqual(@as(usize, 1), hb.sync_calls);

    // Idle frame should NOT invoke host syncWidgets again (0% idle sync)
    _ = reconciler_mod.runSettledTwoPhaseFrame(&uic_nat, &pctx_nat, &arena_nat, rec_nat, false, &h_nat, H.build);
    try std.testing.expectEqual(@as(usize, 1), hb.sync_calls);

    // Simulate native click, toggle, slider, and text edit -> verify same-frame upstream label settle!
    hb.simulateClick(btn_wid);
    hb.simulateToggle(chk_wid, true);
    hb.simulateSlider(sld_wid, 0.75);
    hb.simulateTextEdit(tf_wid, "zig-native");
    hb.flushEventsToContext(&pctx_nat);

    _ = reconciler_mod.runSettledTwoPhaseFrame(&uic_nat, &pctx_nat, &arena_nat, rec_nat, false, &h_nat, H.build);
    pctx_nat.clearFrameInput();

    try std.testing.expectEqual(@as(u32, 1), st_nat.clicks);
    try std.testing.expect(st_nat.enabled);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), st_nat.gain, 0.001);
    try std.testing.expectEqualStrings("zig-native", st_nat.query_buf[0..st_nat.query_len]);
    // Ensure upstream label settled to "Clicks: 1" in the SAME frame
    try std.testing.expectEqual(@as(usize, 2), hb.sync_calls);
    var saw_clicks_1 = false;
    var it = hb.entries.valueIterator();
    while (it.next()) |e| {
        if (e.desc.kind == .label and std.mem.eql(u8, e.desc.textSlice(), "Clicks: 1")) {
            saw_clicks_1 = true;
            break;
        }
    }
    try std.testing.expect(saw_clicks_1);

    // 3. Hybrid mode: surfaces stay in Skia, interactive controls mount as native widgets
    var hb_hyb = platform.HeadlessNativeBackend.init(std.testing.allocator);
    defer hb_hyb.deinit();
    var iface_hyb = hb_hyb.backend();
    pctx_skia.backend_mode = .hybrid;
    pctx_skia.bindNativeBackend(&iface_hyb);
    pctx_skia.force_full_redraw = true;
    uic_skia.backend_mode = .hybrid;
    uic_skia.had_synced_native_widgets = false;
    uic_skia.last_native_sync_hash = 0;

    try std.testing.expect(reconciler_mod.runSettledTwoPhaseFrame(&uic_skia, &pctx_skia, &arena_skia, rec_skia, false, &h_skia, H.build));
    // Hybrid mounts controls only (button, toggle, slider, dropdown, text_field = 5), NOT panel/heading/label
    try std.testing.expectEqual(@as(usize, 5), hb_hyb.widgetCount());
    try std.testing.expectEqual(@as(usize, 0), hb_hyb.countByKind(.panel));
    try std.testing.expectEqual(@as(usize, 0), hb_hyb.countByKind(.label));

    // Airspace test: opening a Skia overlay occludes underlying controls -> unmounts native widgets so Skia modal paints cleanly on top
    st_skia.show_modal = true;
    pctx_skia.force_full_redraw = true;
    try std.testing.expect(reconciler_mod.runSettledTwoPhaseFrame(&uic_skia, &pctx_skia, &arena_skia, rec_skia, false, &h_skia, H.build));
    try std.testing.expectEqual(@as(usize, 0), hb_hyb.widgetCount());
}

test "dual backend: ctx.withBackend subtree scoping, custom Painter recording, and native renderToPng" {
    var hb = platform.HeadlessNativeBackend.init(std.testing.allocator);
    defer hb.deinit();
    var iface = hb.backend();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();

    var pctx = platform.PlatformContext{ .width = 360, .height = 280, .backend_mode = .skia };
    pctx.bindHostStores(&store, &snap);
    pctx.bindNativeBackend(&iface);

    const RecordingPainter = struct {
        const Self = @This();
        fill_rects: usize = 0,
        stroke_rects: usize = 0,
        text_draws: usize = 0,
        clears: usize = 0,
        font_sizes: graphics.FontSizes = .{},

        fn painter(self: *Self) graphics.Painter {
            return .{ .ptr = self, .vtable = &.{
                .save = struct {
                    fn f(_: *anyopaque) i32 {
                        return 0;
                    }
                }.f,
                .restore = struct {
                    fn f(_: *anyopaque) void {}
                }.f,
                .restoreToCount = struct {
                    fn f(_: *anyopaque, _: i32) void {}
                }.f,
                .clipRect = struct {
                    fn f(_: *anyopaque, _: graphics.RectData) void {}
                }.f,
                .clear = struct {
                    fn f(ptr: *anyopaque, _: u32) void {
                        const s: *Self = @ptrCast(@alignCast(ptr));
                        s.clears += 1;
                    }
                }.f,
                .fillRect = struct {
                    fn f(ptr: *anyopaque, _: graphics.RectData, _: u32, _: f32) void {
                        const s: *Self = @ptrCast(@alignCast(ptr));
                        s.fill_rects += 1;
                    }
                }.f,
                .strokeRect = struct {
                    fn f(ptr: *anyopaque, _: graphics.RectData, _: u32, _: f32, _: f32) void {
                        const s: *Self = @ptrCast(@alignCast(ptr));
                        s.stroke_rects += 1;
                    }
                }.f,
                .drawLine = struct {
                    fn f(_: *anyopaque, _: f32, _: f32, _: f32, _: f32, _: u32, _: f32) void {}
                }.f,
                .fillCircle = struct {
                    fn f(_: *anyopaque, _: f32, _: f32, _: f32, _: u32) void {}
                }.f,
                .measureText = struct {
                    fn f(ptr: *anyopaque, role: graphics.FontRole, text: []const u8) f32 {
                        const s: *const Self = @ptrCast(@alignCast(ptr));
                        return s.font_sizes.estimateTextWidth(role, text);
                    }
                }.f,
                .drawText = struct {
                    fn f(ptr: *anyopaque, _: graphics.FontRole, _: []const u8, _: f32, _: f32, _: u32) void {
                        const s: *Self = @ptrCast(@alignCast(ptr));
                        s.text_draws += 1;
                    }
                }.f,
            } };
        }
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var uic = ui.Context.initNative(arena.allocator(), &pctx, .{});
    defer uic.deinit();

    var rec_painter = RecordingPainter{};
    uic.backend_mode = .skia;
    uic.setPainter(rec_painter.painter());

    const MixedView = struct {
        clicks: u32 = 0,
        fn build(self: *@This(), _: *platform.PlatformContext, ctx_ui: *ui.Context) void {
            var col = ctx_ui.column(.{ .preset = .panel_card, .w = .pixels(300), .h = .pixels(220) });
            defer col.end();
            ctx_ui.heading("Custom Painter Top");
            {
                var nat = ctx_ui.withBackend(.native);
                defer nat.end();
                if (ctx_ui.btn("Native Child##sub_btn", .{})) {
                    self.clicks += 1;
                }
            }
            ctx_ui.label("Back to Painter", null);
        }
    };
    var mv = MixedView{};
    const Adapter = struct {
        mv: *MixedView,
        uic: *ui.Context,
        fn build(a: *@This(), c: *platform.PlatformContext) void {
            a.mv.build(c, a.uic);
        }
    };
    var ad = Adapter{ .mv = &mv, .uic = &uic };
    pctx.force_full_redraw = true;
    try std.testing.expect(ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &ad, Adapter.build));

    // Painter received panel + heading + label (and NOT the native-scoped button)
    try std.testing.expectEqual(@as(usize, 1), rec_painter.clears);
    try std.testing.expect(rec_painter.fill_rects >= 1);
    try std.testing.expectEqual(@as(usize, 2), rec_painter.text_draws);
    // Native backend received ONLY the scoped button
    try std.testing.expectEqual(@as(usize, 1), hb.widgetCount());
    try std.testing.expectEqual(@as(usize, 1), hb.countByKind(.button));

    // Now switch to full .native mode (no Skia fonts/canvas) and verify ui.renderToPng still renders valid PNG!
    uic.setPainter(null);
    uic.backend_mode = .native;
    const png_bytes = try ui.renderToPng(std.testing.allocator, 360, 280, 1.0, &uic, &pctx, &arena, &ad, Adapter.build);
    defer std.testing.allocator.free(png_bytes);
    try std.testing.expect(png_bytes.len > 8);
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", png_bytes[0..8]);
    // Ensure uic state was cleanly restored after renderToPng
    try std.testing.expect(!uic.has_skia_fonts);
    try std.testing.expect(!uic.force_painter_fallback);
}

test "dual backend: titlebar, thinProgressBar, and runTwoPhaseFrame native dirty/idle return semantics" {
    var hb = platform.HeadlessNativeBackend.init(std.testing.allocator);
    defer hb.deinit();
    var iface = hb.backend();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();

    var pctx = platform.PlatformContext{ .width = 480, .height = 300, .backend_mode = .native };
    pctx.bindHostStores(&store, &snap);
    pctx.bindNativeBackend(&iface);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var uic = ui.Context.initNative(arena.allocator(), &pctx, .{});
    defer uic.deinit();

    const State = struct {
        progress: f32 = 0.4,
        clicks: u32 = 0,
        uic: *ui.Context,

        fn build(s: *@This(), _: *platform.PlatformContext) void {
            s.uic.titlebar("Native Bar", &.{.{ .text = "v1" }});
            var col = s.uic.column(.{ .preset = .panel_card, .w = .pixels(440), .h = .pixels(200) });
            defer col.end();
            var stack_hdr = "Stack Heading".*;
            s.uic.heading(&stack_hdr);
            @memset(&stack_hdr, 0xff);
            s.uic.label(s.uic.fmt("Clicks: {d}", .{s.clicks}), null);
            s.uic.thinProgressBar(s.progress, 2, 240, 6);
            if (s.uic.btn("Bump##bump", .{ .variant = .primary })) {
                s.clicks += 1;
                s.progress = 0.8;
            }
        }
    };
    var st = State{ .uic = &uic };

    // Initial full redraw in native mode returns true and mounts titlebar + progress + button + labels
    pctx.force_full_redraw = true;
    try std.testing.expect(ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));
    try std.testing.expect(hb.countByKind(.progress) == 1);
    try std.testing.expect(hb.countByKind(.panel) >= 2);
    try std.testing.expect(hb.countByKind(.label) >= 3);
    try std.testing.expectEqual(@as(usize, 1), hb.sync_calls);
    var saw_stack_hdr = false;
    var hdr_it = hb.entries.valueIterator();
    while (hdr_it.next()) |e| {
        if (e.desc.kind == .label and std.mem.eql(u8, e.desc.textSlice(), "Stack Heading")) {
            saw_stack_hdr = true;
            break;
        }
    }
    try std.testing.expect(saw_stack_hdr);

    // Next idle frame returns false and does not resync
    try std.testing.expect(!ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));
    try std.testing.expectEqual(@as(usize, 1), hb.sync_calls);

    // Simulated native click returns true on the dirty frame and updates progress + label
    const bump_wid = uic.resolveIdAndLabel("Bump##bump").wid;
    hb.simulateClick(bump_wid);
    hb.flushEventsToContext(&pctx);
    try std.testing.expect(ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));
    pctx.clearFrameInput();
    try std.testing.expectEqual(@as(u32, 1), st.clicks);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), st.progress, 0.001);
    try std.testing.expectEqual(@as(usize, 2), hb.sync_calls);

    // Settled idle frame returns false again
    try std.testing.expect(!ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));
}

test "dual backend: native textFieldEx isolates Skia key input, coalesces search events, and propagates focusAndSelectAll" {
    var hb = platform.HeadlessNativeBackend.init(std.testing.allocator);
    defer hb.deinit();
    var iface = hb.backend();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snapshot = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snapshot.deinit();

    var pctx = platform.PlatformContext{ .width = 480, .height = 240, .backend_mode = .native };
    pctx.bindHostStores(&store, &snapshot);
    pctx.bindNativeBackend(&iface);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var uic = ui.Context.initNative(arena.allocator(), &pctx, .{});
    defer uic.deinit();

    const State = struct {
        buf: [64]u8 = blk: {
            var b: [64]u8 = @splat(0);
            @memcpy(b[0..5], "hello");
            break :blk b;
        },
        len: usize = 5,
        changed_frames: usize = 0,
        uic: *ui.Context,

        fn build(s: *@This(), _: *platform.PlatformContext) void {
            var col = s.uic.column(.{ .w = .pixels(320), .h = .pixels(160), .padding = ui.Padding.all(12) });
            defer col.end();
            const res = s.uic.textFieldEx("##search", &s.buf, &s.len, "Search...", .{
                .w = .pixels(240),
                .h = 28,
                .is_search = true,
            });
            if (res.changed) s.changed_frames += 1;
        }
    };
    var st = State{ .uic = &uic };

    pctx.force_full_redraw = true;
    try std.testing.expect(ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));
    const tf_wid = uic.resolveIdAndLabel("##search").wid;
    try std.testing.expect(!ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));

    // Focus widget natively, then send duplicate .text_changed events + stray Skia text_input/key events
    hb.simulateTextEdit(tf_wid, "hello!");
    pctx.pushNativeEvent(.{ .wid = tf_wid, .kind = .text_changed });
    pctx.pushNativeEvent(.{ .wid = tf_wid, .kind = .text_changed });
    pctx.pushTextInput("STRAY");
    pctx.pushKeyEvent(.{ .key = .backspace });

    const changed_before = st.changed_frames;
    try std.testing.expect(ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));
    pctx.clearFrameInput();
    try std.testing.expectEqualStrings("hello!", st.buf[0..st.len]);
    try std.testing.expectEqual(changed_before + 1, st.changed_frames);
    try std.testing.expect(!ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));

    // Moving mouse hover over the focused native text field must NOT trigger host syncs
    const syncs_after_settle = hb.sync_calls;
    const tf_bounds = hb.findWidget(tf_wid).?.desc.bounds;
    pctx.mouse_x = tf_bounds.left + 20.0;
    pctx.mouse_y = tf_bounds.top + 10.0;
    _ = ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build);
    pctx.mouse_x = tf_bounds.right + 40.0;
    pctx.mouse_y = tf_bounds.bottom + 40.0;
    _ = ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build);
    try std.testing.expectEqual(syncs_after_settle, hb.sync_calls);

    // focusScoped / focused_id keeps select_all_on_focus = false
    uic.focused_id = 0;
    pctx.force_full_redraw = true;
    try std.testing.expect(ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));
    try std.testing.expect(!hb.findWidget(tf_wid).?.desc.flags.focused);

    uic.focusScoped(&.{}, "##search");
    try std.testing.expect(ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));
    try std.testing.expect(hb.findWidget(tf_wid).?.desc.flags.focused);
    try std.testing.expect(!hb.findWidget(tf_wid).?.desc.flags.select_all_on_focus);

    // focusAndSelectAll propagates select_all_on_focus = true for one sync, then clears on the next frame
    uic.focusAndSelectAll(tf_wid);
    try std.testing.expect(ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));
    try std.testing.expect(hb.findWidget(tf_wid).?.desc.flags.focused);
    try std.testing.expect(hb.findWidget(tf_wid).?.desc.flags.select_all_on_focus);

    // Clear idle settle checks: one sync clears select_all_on_focus to false, then settles idle
    var cleared = false;
    for (0..3) |_| {
        _ = ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build);
        if (!hb.findWidget(tf_wid).?.desc.flags.select_all_on_focus) {
            cleared = true;
            break;
        }
    }
    try std.testing.expect(cleared);
    try std.testing.expect(!ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));
}

test "dual backend: nativeTextEditor mounts text_view, updates status bar Ln/Col and word counts, toggles Wrap/Mono, and renders to PNG" {
    var hb = platform.HeadlessNativeBackend.init(std.testing.allocator);
    defer hb.deinit();
    var iface = hb.backend();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snapshot = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snapshot.deinit();

    var pctx = platform.PlatformContext{ .width = 560, .height = 360, .backend_mode = .native };
    pctx.bindHostStores(&store, &snapshot);
    pctx.bindNativeBackend(&iface);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var uic = ui.Context.initNative(arena.allocator(), &pctx, .{});
    defer uic.deinit();

    const State = struct {
        doc: ui.TextEditorState = ui.TextEditorState.init("Alpha line"),
        last_res: ui.TextEditorResult = .{},
        uic: *ui.Context,

        fn build(s: *@This(), _: *platform.PlatformContext) void {
            var col = s.uic.column(.{ .w = .pixels(520), .h = .pixels(320), .padding = ui.Padding.all(16) });
            defer col.end();
            s.last_res = s.uic.nativeTextEditorInline("##notes_editor", &s.doc, .{
                .title = "Notes",
                .placeholder = "Write notes...",
                .h = 220,
            });
        }
    };
    var st = State{ .uic = &uic };

    pctx.force_full_redraw = true;
    try std.testing.expect(ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));
    try std.testing.expect(uic.last_input_rect_count > 0);
    try std.testing.expectEqual(@as(usize, 1), hb.countByKind(.text_view));
    try std.testing.expect(!ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));

    const body_wid = uic.resolveNativeTextEditorBodyWid("##notes_editor");
    try std.testing.expectEqual(body_wid, st.last_res.body_wid);

    // Edit multi-line text and update selection -> status bar updates Ln/Col + word counts in same settled frame
    hb.simulateTextEdit(body_wid, "First line\nSecond line words");
    hb.simulateSelection(body_wid, 11 + 7, 11 + 11); // selects "line" on line 2 (cols 8..12)
    hb.flushEventsToContext(&pctx);

    try std.testing.expect(ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));
    pctx.clearFrameInput();
    try std.testing.expectEqualStrings("First line\nSecond line words", st.doc.slice());
    try std.testing.expectEqual(@as(usize, 2), st.last_res.line_count);
    try std.testing.expectEqual(@as(usize, 5), st.last_res.word_count);
    try std.testing.expectEqual(@as(usize, 2), st.last_res.cursor_line);
    try std.testing.expectEqual(@as(usize, 12), st.last_res.cursor_col);
    try std.testing.expectEqual(@as(usize, 4), st.last_res.selection_len);
    try std.testing.expect(!ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));

    var saw_ln_col = false;
    var saw_counts = false;
    var it = hb.entries.valueIterator();
    while (it.next()) |e| {
        if (e.desc.kind == .label) {
            if (std.mem.eql(u8, e.desc.textSlice(), "Ln 2, Col 12 (4 selected)")) saw_ln_col = true;
            if (std.mem.eql(u8, e.desc.textSlice(), "2 ln · 5 w · 28 ch")) saw_counts = true;
        }
    }
    try std.testing.expect(saw_ln_col);
    try std.testing.expect(saw_counts);

    // Toggle Wrap: On -> Off and Body -> Mono via toolbar buttons
    uic.pushId("##notes_editor");
    const wrap_wid = uic.resolveIdAndLabel("Wrap: On##wrap").wid;
    const font_wid = uic.resolveIdAndLabel("Body##font").wid;
    uic.popId();

    hb.simulateClick(wrap_wid);
    hb.simulateClick(font_wid);
    hb.flushEventsToContext(&pctx);
    try std.testing.expect(ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));
    pctx.clearFrameInput();
    try std.testing.expect(!hb.findWidget(body_wid).?.desc.flags.word_wrap);
    try std.testing.expectEqual(graphics.FontRole.mono, hb.findWidget(body_wid).?.desc.font_role);
    try std.testing.expect(!ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));

    // Render offscreen PNG fallback and verify two-phase input/paint rect determinism
    const png_bytes = try ui.renderToPng(std.testing.allocator, 560, 360, 1.0, &uic, &pctx, &arena, &st, State.build);
    defer std.testing.allocator.free(png_bytes);
    try std.testing.expect(png_bytes.len > 8);
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", png_bytes[0..8]);
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
}

test "dual backend: code text_view propagates syntax_lang, show_line_numbers, pending_selection, and native overlayBox keeps background text_view mounted" {
    var hb = platform.HeadlessNativeBackend.init(std.testing.allocator);
    defer hb.deinit();
    var iface = hb.backend();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snapshot = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snapshot.deinit();

    var pctx = platform.PlatformContext{ .width = 640, .height = 400, .backend_mode = .native };
    pctx.bindHostStores(&store, &snapshot);
    pctx.bindNativeBackend(&iface);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var uic = ui.Context.initNative(arena.allocator(), &pctx, .{});
    defer uic.deinit();

    const State = struct {
        doc: ui.TextEditorState = ui.TextEditorState.init("pub fn main() void {\n    const target = 42;\n}\n"),
        query: platform.InlineString(64) = .{},
        show_overlay: bool = false,
        pending_sel: ?graphics.NativeWidgetSelection = null,
        saw_arrow_down: bool = false,
        last_res: ui.TextEditorResult = .{},
        uic: *ui.Context,

        fn build(s: *@This(), _: *platform.PlatformContext) void {
            var root = s.uic.column(.{ .w = .pixels(600), .h = .pixels(360), .padding = ui.Padding.all(12) });
            defer root.end();

            s.last_res = s.uic.nativeTextEditorInline("##code_body", &s.doc, .{
                .title = "main.zig",
                .use_body_font = false,
                .word_wrap = false,
                .show_line_numbers = true,
                .syntax_lang = .zig,
                .pending_selection = s.pending_sel,
                .h = 300,
            });
            if (s.pending_sel) |ps| {
                s.uic.setSelection(s.last_res.body_wid, ps.anchor, ps.cursor);
                s.pending_sel = null;
                s.uic.invalidateWindow();
            }

            if (s.show_overlay) {
                var ov = s.uic.overlayBox(ui.Rect.xywh(120, 48, 360, 120), .{ .preset = .panel_card, .padding = ui.Padding.all(12) });
                defer ov.end();
                const tf = s.uic.searchFieldInline("##quick", &s.query, "Search...", .{ .w = .fill, .h = 28 });
                if (tf.arrow_down) s.saw_arrow_down = true;
            }
        }
    };
    var st = State{ .uic = &uic };
    pctx.force_full_redraw = true;
    try std.testing.expect(ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));

    const body_wid = uic.resolveNativeTextEditorBodyWid("##code_body");
    const tv_desc = hb.findWidget(body_wid).?.desc;
    try std.testing.expect(tv_desc.flags.show_line_numbers);
    try std.testing.expectEqual(@backingInt(graphics.SyntaxLanguage.zig), tv_desc.syntax_lang);

    // Jump selection to "target" on line 2 via Context.setSelection (survives settle passes and auto-clears after sync)
    const idx: u32 = @intCast(std.mem.indexOf(u8, st.doc.slice(), "target").?);
    uic.setSelection(body_wid, idx, idx + 6);
    pctx.force_full_redraw = true;
    try std.testing.expect(ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));
    const sel_after = iface.readWidgetSelection(body_wid).?;
    try std.testing.expectEqual(idx, sel_after.anchor);
    try std.testing.expectEqual(idx + 6, sel_after.cursor);
    try std.testing.expectEqual(@as(usize, 2), st.last_res.cursor_line);
    // One follow-up sync clears apply_selection = false, then settles idle
    _ = ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build);
    try std.testing.expect(!hb.findWidget(body_wid).?.desc.flags.apply_selection);
    try std.testing.expect(!ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));

    // Show overlayBox in native mode: background text_view remains mounted + NSSearchField receives arrow_down
    st.show_overlay = true;
    pctx.force_full_redraw = true;
    try std.testing.expect(ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));
    try std.testing.expectEqual(@as(usize, 1), hb.countByKind(.text_view));
    try std.testing.expectEqual(@as(usize, 1), hb.countByKind(.text_field));

    const quick_wid = uic.resolveIdAndLabel("##quick").wid;
    hb.simulateTextArrowDown(quick_wid);
    hb.flushEventsToContext(&pctx);
    _ = ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build);
    pctx.clearFrameInput();
    try std.testing.expect(st.saw_arrow_down);

    // PNG fallback renders syntax-colored code + line numbers cleanly with deterministic rect count
    st.show_overlay = false;
    const png_bytes = try ui.renderToPng(std.testing.allocator, 640, 400, 1.0, &uic, &pctx, &arena, &st, State.build);
    defer std.testing.allocator.free(png_bytes);
    try std.testing.expect(png_bytes.len > 8);
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
}

test "DualBackend SplitTree horizontal/vertical sashes and multi-pane setSelection in native mode" {
    var hb = platform.HeadlessNativeBackend.init(std.testing.allocator);
    defer hb.deinit();
    var iface = hb.backend();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snapshot = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snapshot.deinit();

    var pctx = platform.PlatformContext{ .width = 900, .height = 600, .backend_mode = .native };
    pctx.bindHostStores(&store, &snapshot);
    pctx.bindNativeBackend(&iface);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var uic = ui.Context.initNative(arena.allocator(), &pctx, .{});
    defer uic.deinit();
    uic.ux = .{};

    const dock = @import("dock.zig");
    const State = struct {
        uic: *ui.Context,
        tree: dock.SplitTree(6) = .{},
        panes: [6]dock.PaneTabGroup(4) = @splat(.{}),
        buf_a: [256]u8 = undefined,
        len_a: usize = 0,
        buf_b: [256]u8 = undefined,
        len_b: usize = 0,
        wids: [6]u64 = @splat(0),
        jump_both: bool = false,

        fn leaf(ctx: *@This(), pane_idx: usize, pane_count: usize, w_spec: ui.Size, h_px: f32) void {
            _ = pane_count;
            const scopes = [_][]const u8{ "sp0", "sp1", "sp2", "sp3", "sp4", "sp5" };
            var sc = ctx.uic.scopedState(scopes[pane_idx]);
            defer sc.end();
            var col = ctx.uic.column(.{ .w = w_spec, .h = .pixels(h_px), .padding = ui.Padding.all(0), .gap = 0 });
            defer col.end();
            ctx.wids[pane_idx] = ctx.uic.resolveIdAndLabel("##pane_code").wid;
            const is_b = (pane_idx == 1);
            const buf = if (is_b) &ctx.buf_b else &ctx.buf_a;
            const len = if (is_b) &ctx.len_b else &ctx.len_a;
            _ = ctx.uic.textAreaEx("##pane_code", buf, len, "", .{
                .w = .fill,
                .h = h_px,
                .borderless = true,
                .use_body_font = false,
                .show_line_numbers = true,
                .syntax_lang = .zig,
            });
        }

        fn build(ctx: *@This(), p: *platform.PlatformContext) void {
            _ = p;
            if (ctx.uic.pass == .input and ctx.jump_both) {
                ctx.jump_both = false;
                if (ctx.wids[0] != 0) ctx.uic.setSelection(ctx.wids[0], 6, 11);
                if (ctx.wids[1] != 0) ctx.uic.setSelection(ctx.wids[1], 2, 8);
            }
            ctx.uic.splitTreeEx(&ctx.tree, 560.0, .{ .min_ratio = 0.18, .max_ratio = 0.82, .enable_vertical_sash = true }, ctx, leaf);
        }
    };

    var st = State{ .uic = &uic };
    const txt_a = "const alpha = 10;\n";
    const txt_b = "// second buffer\n";
    @memcpy(st.buf_a[0..txt_a.len], txt_a);
    st.len_a = txt_a.len;
    @memcpy(st.buf_b[0..txt_b.len], txt_b);
    st.len_b = txt_b.len;

    // Create horizontal split (0 | 1) and vertical split (1 / 2) => 3 leaves, 2 sashes
    const p1 = st.tree.splitLeaf(0, false, false).?;
    try std.testing.expectEqual(@as(usize, 1), p1);
    const p2 = st.tree.splitLeaf(1, true, false).?;
    try std.testing.expectEqual(@as(usize, 2), p2);

    pctx.force_full_redraw = true;
    try std.testing.expect(ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));
    try std.testing.expect(uic.last_input_rect_count > 0);
    try std.testing.expectEqual(@as(usize, 3), hb.countByKind(.text_view));
    try std.testing.expectEqual(@as(usize, 2), hb.countByKind(.divider));

    // Program selections on both pane 0 and pane 1 in the same frame and verify neither overwrites the other
    st.jump_both = true;
    pctx.force_full_redraw = true;
    try std.testing.expect(ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));

    const sel0 = iface.readWidgetSelection(st.wids[0]).?;
    const sel1 = iface.readWidgetSelection(st.wids[1]).?;
    try std.testing.expectEqual(@as(u32, 6), sel0.anchor);
    try std.testing.expectEqual(@as(u32, 11), sel0.cursor);
    try std.testing.expectEqual(@as(u32, 2), sel1.anchor);
    try std.testing.expectEqual(@as(u32, 8), sel1.cursor);

    const png_bytes = try ui.renderToPng(std.testing.allocator, 900, 600, 1.0, &uic, &pctx, &arena, &st, State.build);
    defer std.testing.allocator.free(png_bytes);
    try std.testing.expect(png_bytes.len > 8);
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
}

test "DualBackend hybrid mode hides occluded text_view without destroying it and restores on close" {
    const surface = try skia.Surface.initRasterN32Premul(640, 400);
    defer surface.deinit();

    var hb = platform.HeadlessNativeBackend.init(std.testing.allocator);
    defer hb.deinit();
    var iface = hb.backend();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snapshot = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snapshot.deinit();

    var pctx = platform.PlatformContext{ .width = 640, .height = 400, .backend_mode = .hybrid };
    pctx.canvas = surface.canvas().ptr;
    pctx.bindHostStores(&store, &snapshot);
    pctx.bindNativeBackend(&iface);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fonts = ui.FontSet.init(&pctx, .{});
    defer fonts.deinit();
    var uic = fonts.initContext(arena.allocator(), &pctx);
    defer uic.deinit();
    uic.backend_mode = .hybrid;

    const State = struct {
        uic: *ui.Context,
        doc: ui.TextEditorState = ui.TextEditorState.init("pub fn main() void {}\n"),
        show_modal: bool = false,

        fn build(s: *@This(), _: *platform.PlatformContext) void {
            const modal_r = ui.Rect.xywh(100, 40, 440, 260);
            if (s.uic.latch(bool, s.show_modal)) {
                s.uic.setBlockingOverlay(modal_r);
            } else {
                s.uic.setBlockingOverlay(null);
            }
            var root = s.uic.column(.{ .w = .pixels(640), .h = .pixels(400), .padding = ui.Padding.all(10) });
            defer root.end();
            _ = s.uic.textAreaEx("##hybrid_editor", &s.doc.buf, &s.doc.len, "", .{
                .w = .fill,
                .h = 340,
                .borderless = true,
                .use_body_font = false,
                .show_line_numbers = true,
                .syntax_lang = .zig,
            });
            if (s.uic.latch(bool, s.show_modal)) {
                var ov = s.uic.overlayBox(modal_r, .{ .padding = ui.Padding.all(12) });
                defer ov.end();
                s.uic.label("Modal Overlay", s.uic.theme.text_primary);
            }
        }
    };

    var st = State{ .uic = &uic };
    const editor_wid = uic.resolveIdAndLabel("##hybrid_editor").wid;

    pctx.force_full_redraw = true;
    try std.testing.expect(ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));
    try std.testing.expectEqual(@as(usize, 1), hb.countByKind(.text_view));
    try std.testing.expect(!hb.findWidget(editor_wid).?.desc.flags.hidden);

    // Open blocking Skia overlay -> text_view stays mounted (preserving undo/scroll), marked hidden = true
    st.show_modal = true;
    pctx.force_full_redraw = true;
    try std.testing.expect(ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));
    try std.testing.expectEqual(@as(usize, 1), hb.countByKind(.text_view));
    try std.testing.expect(hb.findWidget(editor_wid).?.desc.flags.hidden);

    // Close overlay -> text_view un-hides (hidden = false) cleanly with deterministic rect counts
    st.show_modal = false;
    pctx.force_full_redraw = true;
    try std.testing.expect(ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));
    // Settle one more frame so beginPass clears retained_overlay_rects from the closed modal.
    try std.testing.expect(ui.runTwoPhaseFrame(&uic, &pctx, &arena, false, &st, State.build));
    try std.testing.expectEqual(@as(usize, 1), hb.countByKind(.text_view));
    try std.testing.expect(!hb.findWidget(editor_wid).?.desc.flags.hidden);
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
}

test "pure BackendMode.native (ctx.canvas == null): chrome, list, modeLine, contextMenu, pdfViewerSource, imageViewer, and staticCallbacks" {
    var hb = platform.HeadlessNativeBackend.init(std.testing.allocator);
    defer hb.deinit();
    var iface = hb.backend();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snapshot = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snapshot.deinit();

    var pctx = platform.PlatformContext{
        .width = 900,
        .height = 600,
        .backend_mode = .native,
        .native_mouse_captured = true,
    };
    pctx.bindHostStores(&store, &snapshot);
    pctx.bindNativeBackend(&iface);

    const StaticDemo = struct {
        frame_arena: std.heap.ArenaAllocator,
        ui_ctx: ui.Context,
        expanded_sec: bool = true,
        expanded_dir: bool = false,
        icon_clicks: usize = 0,
        pill_clicks: usize = 0,
        row_clicks: usize = 0,
        row_action_clicks: usize = 0,
        tab_clicks: usize = 0,
        chip_clicks: usize = 0,
        ml_title_clicks: usize = 0,
        ml_git_clicks: usize = 0,
        ml_split_clicks: usize = 0,
        ctx_menu: ui.ContextMenuState = .{},
        ctx_selected: ?usize = null,
        pdf_state: ui.PdfViewState = .{},
        img_state: ui.ImageViewState = .{},

        pub fn init(self: *@This(), ctx: *platform.PlatformContext) void {
            self.ui_ctx = ui.Context.initNative(self.frame_arena.allocator(), ctx, .{});
            self.ui_ctx.backend_mode = .native;
        }

        pub fn deinit(self: *@This()) void {
            self.ui_ctx.deinit();
            self.frame_arena.deinit();
        }

        pub fn build(s: *@This(), _: *platform.PlatformContext) void {
            const c = &s.ui_ctx;
            var col = c.column(.{ .w = .pixels(900), .h = .pixels(600), .padding = ui.Padding.all(8), .gap = 4 });
            defer col.end();

            if (c.iconButton("##act_files", .files, .{ .w = 32, .h = 32, .active = true, .show_active_bar = true })) {
                s.icon_clicks += 1;
            }
            if (c.searchPill("##top_search", "Search workspace...", false, ui.Rect.xywh(120, 8, 260, 24), ui.Rect.xywh(0, 0, 900, 40))) {
                s.pill_clicks += 1;
            }
            _ = c.collapsibleSectionWithAction("WORKSPACE##sec_ws", &s.expanded_sec, "12", "+");
            const lr = c.listItemEx(.{
                .label = "main.zig##row_main",
                .meta = "src/",
                .icon_text = "W1",
                .icon_bg = graphics.Color.rgb(37, 99, 235),
                .action_label = "×",
                .selected = true,
            });
            if (lr.clicked) s.row_clicks += 1;
            if (lr.action_clicked) s.row_action_clicks += 1;

            _ = c.treeFolderNodeEx("src##dir_src", 1, &s.expanded_dir, "4");
            if (c.panelTabWithBadge("Problems##tab_prob", true, 3)) {
                s.tab_clicks += 1;
            }
            if (c.chip("Unified##chip_uni", .{ .active = true, .h = 22 })) {
                s.chip_clicks += 1;
            }

            _ = c.pdfViewerSource("##nat_pdf", 200, 90, &s.pdf_state, .{ .raw_bytes = ui.SAMPLE_PDF_DOC });
            _ = c.imageViewer("##nat_img", 200, 90, &s.img_state, .{ .file_path = "logo.png" });

            var ov1 = c.overlayBox(ui.Rect.xywh(40, 40, 200, 60), .{ .bg_color = c.theme.bg_card, .corner_radius = 8.0 });
            ov1.end();
            var ov2 = c.overlayBox(ui.Rect.xywh(260, 40, 200, 60), .{ .bg_color = c.theme.bg_panel, .corner_radius = 8.0 });
            ov2.end();

            const menu_items = [_]ui.ContextMenuItem{
                .{ .label = "Open to Side##cm_side", .shortcut = "Cmd+\\" },
                .{ .separator = true },
                .{ .label = "Close##cm_close", .danger = true },
            };
            if (c.contextMenu("##nat_ctx_menu", &s.ctx_menu, 180.0, &menu_items)) |idx| {
                s.ctx_selected = idx;
            }
        }
    };

    const cbs = ui.staticCallbacks(StaticDemo, StaticDemo.build);
    cbs.init(&pctx);
    defer cbs.deinit(&pctx);

    const state: *StaticDemo = @ptrCast(@alignCast(pctx.state.?));
    try std.testing.expect(cbs.tick(&pctx));
    try std.testing.expect(hb.findWidget(ui.id("##act_files")).?.desc.icon_id != 0);
    try std.testing.expectEqual(@as(usize, 1), hb.countByKind(.pdf_view));
    try std.testing.expectEqual(@as(usize, 1), hb.countByKind(.image_view));
    // Two sibling overlayBox calls must emit distinct panel WIDs (at least 2 in_overlay panels)
    var overlay_panel_wids: [8]u64 = undefined;
    var overlay_panel_count: usize = 0;
    var ov_it = hb.entries.valueIterator();
    while (ov_it.next()) |ent| {
        if (ent.desc.kind == .panel and ent.desc.flags.in_overlay) {
            overlay_panel_wids[overlay_panel_count] = ent.desc.wid;
            overlay_panel_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), overlay_panel_count);
    try std.testing.expect(overlay_panel_wids[0] != overlay_panel_wids[1]);

    // Fire native clicks through HeadlessNativeBackend across chrome, list row/action, and ModeLine
    const row_wid = ui.id("main.zig##row_main");
    const row_desc = hb.findWidget(row_wid).?.desc;
    try std.testing.expectEqual(@as(f32, 8.0), row_desc.bounds.left);
    try std.testing.expect(row_desc.float_val > 20.0);
    const row_act_wid = row_wid ^ 0xA11C_7101_5EED;
    hb.simulateClick(ui.id("##act_files"));
    hb.simulateClick(ui.id("##top_search"));
    hb.simulateClick(row_wid);
    hb.simulateClick(row_act_wid);
    hb.simulateClick(ui.id("src##dir_src"));
    hb.simulateClick(ui.id("Problems##tab_prob"));
    hb.simulateClick(ui.id("Unified##chip_uni"));

    hb.flushEventsToContext(&pctx);
    try std.testing.expect(cbs.tick(&pctx));

    try std.testing.expectEqual(@as(usize, 1), state.icon_clicks);
    try std.testing.expectEqual(@as(usize, 1), state.pill_clicks);
    try std.testing.expectEqual(@as(usize, 1), state.row_clicks);
    try std.testing.expectEqual(@as(usize, 1), state.row_action_clicks);
    try std.testing.expect(state.expanded_dir);
    try std.testing.expectEqual(@as(usize, 1), state.tab_clicks);
    try std.testing.expectEqual(@as(usize, 1), state.chip_clicks);

    // Open contextMenu and click a native menu item via HeadlessNativeBackend
    state.ctx_menu.openAt(120, 120, 1);
    pctx.force_full_redraw = true;
    try std.testing.expect(cbs.tick(&pctx));
    try std.testing.expect(state.ctx_menu.open);
    var cm_scope = state.ui_ctx.scopedId("##nat_ctx_menu");
    cm_scope.ctx.pushId(@as(usize, 0));
    const cm_item_wid = state.ui_ctx.resolveIdAndLabel("Open to Side##cm_side").wid;
    cm_scope.ctx.popId();
    cm_scope.end();
    hb.simulateClick(cm_item_wid);
    hb.flushEventsToContext(&pctx);
    try std.testing.expect(cbs.tick(&pctx));
    try std.testing.expectEqual(@as(?usize, 0), state.ctx_selected);
    try std.testing.expect(!state.ctx_menu.open);
}
