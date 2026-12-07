const std = @import("std");
const app = @import("zig_app");

pub fn main(init: std.process.Init) !void {
    var backend: app.BackendMode = .skia;
    var screenshot_path: ?[]const u8 = null;
    var max_frames: ?usize = null;

    const args = try init.minimal.args.toSlice(std.heap.c_allocator);
    defer std.heap.c_allocator.free(args);
    for (args[1..]) |arg_z| {
        const arg: []const u8 = arg_z;
        if (std.mem.startsWith(u8, arg, "--backend=")) {
            if (app.BackendMode.parse(arg["--backend=".len..])) |parsed| {
                backend = parsed;
            }
        } else if (std.mem.startsWith(u8, arg, "--screenshot=")) {
            screenshot_path = arg["--screenshot=".len..];
        } else if (std.mem.startsWith(u8, arg, "--max-frames=")) {
            max_frames = std.fmt.parseInt(usize, arg["--max-frames=".len..], 10) catch null;
        }
    }

    try app.platform.window_host.run(.{
        .title = "zig-app",
        .width = 900,
        .height = 600,
        .dylib_path = "zig-out/lib/libzig_app_counter.dylib",
        .backend = backend,
        .screenshot_path = screenshot_path,
        .max_frames = max_frames,
    });
}
