const app = @import("zig_app");

const Model = struct {
    clicks: u32 = 0,
    show_dirty_overlay: bool = false,
};

comptime {
    app.App(Model, .{}).exportPlugin(view);
}

fn view(model: *Model, ctx: *app.Context) void {
    var column = ctx.column(.{ .preset = .panel_card });
    defer column.end();
    ctx.heading("zig-app");
    // zig-high combinators work on stock Zig; the optional fork also supports lambdas.
    const doubled = app.op.mul(@as(u32, 2)).call(model.clicks);
    ctx.label(ctx.fmt("Clicks: {d} (doubled: {d})", .{ model.clicks, doubled }), null);
    if (ctx.btn("Increment", .{})) model.clicks +%= 1;
}
