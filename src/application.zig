const std = @import("std");
const graphics = @import("graphics");
const ui = @import("ui");
const platform = @import("platform");
const high = @import("zhigh");

/// Supplies the resource lifecycle and plugin ABI around a plain serializable model.
/// Keep host-persistent hooks value-owned (InlineString); high.String is for
/// plugin-owned data and frame-temporary expressions, not host StateStore slices.
pub fn App(comptime Model: type, comptime options: struct {
    version: u64 = 1,
    font_sizes: ui.FontSizes = .{},
    backend: ?graphics.BackendMode = null,
    ux: graphics.UxMetrics = .{},
    theme: ui.Theme = .{},
}) type {
    return struct {
        const Self = @This();
        frame_arena: std.heap.ArenaAllocator,
        fonts: ?ui.FontSet = null,
        ui_ctx: ui.Context,
        doc: Model = .{},

        pub fn init(self: *Self, ctx: *platform.PlatformContext) void {
            const mode = options.backend orelse ctx.backend_mode;
            if (mode == .native and ctx.canvas == null) {
                self.fonts = null;
                self.ui_ctx = ui.Context.initNative(self.frame_arena.allocator(), ctx, options.font_sizes);
            } else {
                const fs = ui.FontSet.init(ctx, options.font_sizes);
                self.fonts = fs;
                self.ui_ctx = self.fonts.?.initContext(self.frame_arena.allocator(), ctx);
            }
            self.ui_ctx.backend_mode = mode;
            self.ui_ctx.ux = options.ux;
            self.ui_ctx.theme = options.theme;
        }

        pub fn deinit(self: *Self) void {
            self.ui_ctx.deinit();
            if (self.fonts) |*f| {
                f.deinit();
                self.fonts = null;
            }
            self.frame_arena.deinit();
        }

        /// Frame-owned conversion works under either zig-high context mode.
        /// The returned high.String must not outlive the current frame.
        pub fn text(self: *Self, bytes: []const u8) std.mem.Allocator.Error!high.String {
            return high.String.fromWithAlloc(self.ui_ctx.arena, bytes);
        }

        /// Renders this application's `view` directly to an encoded PNG byte slice,
        /// falling back to raster Skia even when configured with `.backend = .native` or `.hybrid`.
        pub fn renderPng(
            self: *Self,
            allocator: std.mem.Allocator,
            width: i32,
            height: i32,
            comptime view: fn (*Model, *ui.Context) void,
        ) ![]u8 {
            const Adapter = struct {
                fn build(s: *Self, _: *platform.PlatformContext) void {
                    view(&s.doc, &s.ui_ctx);
                }
            };
            if (self.ui_ctx.platform_ctx) |pctx| {
                return ui.renderToPng(allocator, width, height, pctx.dpi_scale, &self.ui_ctx, pctx, &self.frame_arena, self, Adapter.build);
            }
            var tmp_store = platform.StateStore.init(allocator);
            defer tmp_store.deinit();
            var tmp_snap = platform.SnapshotBuffer.init(allocator);
            defer tmp_snap.deinit();
            var tmp_ctx = platform.PlatformContext{
                .width = @floatFromInt(@max(1, width)),
                .height = @floatFromInt(@max(1, height)),
                .backend_mode = self.ui_ctx.backend_mode,
            };
            tmp_ctx.bindHostStores(&tmp_store, &tmp_snap);
            return ui.renderToPng(allocator, width, height, 1.0, &self.ui_ctx, &tmp_ctx, &self.frame_arena, self, Adapter.build);
        }

        pub fn exportPlugin(comptime view: fn (*Model, *ui.Context) void) void {
            const Adapter = struct {
                fn build(self: *Self, _: *platform.PlatformContext) void {
                    view(&self.doc, &self.ui_ctx);
                }
            };
            ui.exportPlugin(Self, "doc", options.version, Adapter.build);
        }
    };
}

test "App owns frame text and preserves its model across both passes" {
    const skia = @import("skia");
    const surface = try skia.Surface.initRasterN32Premul(320, 240);
    defer surface.deinit();
    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snapshot = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snapshot.deinit();
    var ctx = platform.PlatformContext{ .width = 320, .height = 240 };
    ctx.bindHostStores(&store, &snapshot);
    ctx.canvas = surface.canvas().ptr;
    const Model = struct { count: u32 = 7, show_dirty_overlay: bool = false };
    const Application = App(Model, .{});
    var state = Application{
        .frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .fonts = undefined,
        .ui_ctx = undefined,
    };
    state.init(&ctx);
    defer state.deinit();
    const text = try state.text("A frame string longer than the SSO capacity");
    try std.testing.expectEqualStrings("A frame string longer than the SSO capacity", text.bytes());
    const View = struct {
        fn build(s: *Application, _: *platform.PlatformContext) void {
            var column = s.ui_ctx.column(.{ .w = .pixels(200), .h = .pixels(100) });
            defer column.end();
            s.ui_ctx.label(s.ui_ctx.fmt("Count: {d}", .{s.doc.count}), null);
        }
    };
    ctx.force_full_redraw = true;
    try std.testing.expect(ui.runTwoPhaseFrame(&state.ui_ctx, &ctx, &state.frame_arena, false, &state, View.build));
    try std.testing.expectEqual(@as(u32, 7), state.doc.count);
    ctx.force_full_redraw = false;
    try std.testing.expect(!ui.runTwoPhaseFrame(&state.ui_ctx, &ctx, &state.frame_arena, false, &state, View.build));
}

test "App.renderPng renders valid PNGs for native and hybrid configured apps" {
    const Model = struct { count: u32 = 3, show_dirty_overlay: bool = false };
    const View = struct {
        fn build(m: *Model, ctx_ui: *ui.Context) void {
            var col = ctx_ui.column(.{ .preset = .panel_card, .w = .pixels(240), .h = .pixels(140) });
            defer col.end();
            ctx_ui.heading("PNG Test");
            ctx_ui.label(ctx_ui.fmt("Count: {d}", .{m.count}), null);
            _ = ctx_ui.btn("Ok##ok", .{ .variant = .primary });
        }
    };

    inline for (.{ graphics.BackendMode.native, graphics.BackendMode.hybrid }) |mode| {
        var store = platform.StateStore.init(std.testing.allocator);
        defer store.deinit();
        var snap = platform.SnapshotBuffer.init(std.testing.allocator);
        defer snap.deinit();
        var pctx = platform.PlatformContext{ .width = 320, .height = 200, .backend_mode = mode };
        pctx.bindHostStores(&store, &snap);

        const NativeApp = App(Model, .{ .backend = mode });
        var state = NativeApp{
            .frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator),
            .fonts = null,
            .ui_ctx = undefined,
        };
        state.init(&pctx);
        defer state.deinit();

        const png = try state.renderPng(std.testing.allocator, 320, 200, View.build);
        defer std.testing.allocator.free(png);
        try std.testing.expect(png.len > 8);
        try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", png[0..8]);
    }
}

test "zig-high generational models and captured predicates work through zig-app" {
    const Row = struct { score: i32 };
    var pool = if (high.config.is_explicit) high.Pool(Row).init(std.testing.allocator) else high.Pool(Row).init();
    defer pool.deinit();
    const handle = if (high.config.oom_mode == .@"error") try pool.insert(.{ .score = 42 }) else pool.insert(.{ .score = 42 });
    const above = high.bind(.{@as(i32, 40)}, struct {
        pub fn predicate(threshold: i32, row: Row) bool {
            return row.score > threshold;
        }
    }.predicate);
    try std.testing.expect(above.call(pool.getConst(handle).?));
    try std.testing.expect(pool.remove(handle));
    try std.testing.expect(pool.get(handle) == null);
}
