//! Dynamic library (`dlopen`/`dlsym`) hot-reloader for `libeditor_app.dylib`.
//! Invokes `app_before_reload` on the outgoing `.dylib` prior to `dlclose` so global state
//! can be serialized to JSON and `.dylib`-owned Skia resources are cleanly released.

const std = @import("std");
const app_api = @import("app_api.zig");
const fs_util = @import("fs_util.zig");
const objc = @import("macos/objc.zig");

pub const HotDylib = struct {
    pub const Callbacks = struct {
        init: app_api.AppInitFn,
        tick: app_api.AppTickFn,
        deinit: app_api.AppDeinitFn,
    };

    is_static: bool = false,
    watch_path: [*:0]const u8 = fs_util.DefaultAppLibPath,
    handle: ?*anyopaque = null,
    last_mtime: f64 = 0,
    generation: u32 = 0,
    loaded_temp_path: [256]u8 = undefined,
    has_temp_path: bool = false,

    app_init: ?app_api.AppInitFn = null,
    app_before_reload: ?app_api.AppBeforeReloadFn = null,
    app_on_reload: ?app_api.AppOnReloadFn = null,
    app_tick: ?app_api.AppTickFn = null,
    app_deinit: ?app_api.AppDeinitFn = null,
    app_dump_crash_recovery: ?app_api.AppDumpCrashRecoveryFn = null,

    /// Bind application code linked into the host executable for its full lifetime.
    pub fn initStatic(callbacks: Callbacks) HotDylib {
        return .{
            .is_static = true,
            .app_init = callbacks.init,
            .app_tick = callbacks.tick,
            .app_deinit = callbacks.deinit,
        };
    }

    fn queryMtime(self: *const HotDylib) f64 {
        return fs_util.fileMtimeSec(self.watch_path) orelse 0;
    }

    pub fn checkAndReload(self: *HotDylib, ctx: *app_api.PlatformContext) bool {
        const contexts = [_]*app_api.PlatformContext{ctx};
        return self.checkAndReloadMulti(&contexts);
    }

    pub fn checkAndReloadMulti(self: *HotDylib, contexts: []const *app_api.PlatformContext) bool {
        if (self.is_static) return false;
        if (comptime (fs_util.is_ios or fs_util.is_android or fs_util.is_wasm)) return false;
        const mtime = self.queryMtime();
        if (mtime == 0 or mtime == self.last_mtime) return false;

        self.generation += 1;
        var temp_buf: [256:0]u8 = @splat(0);
        const temp_slice = fs_util.stageCachedDylib(self.watch_path, &temp_buf) orelse return false;

        const new_handle = objc.dlopen(temp_slice.ptr, objc.RTLD_NOW | objc.RTLD_LOCAL) orelse {
            _ = fs_util.unlink(temp_slice.ptr);
            return false;
        };

        const init_sym = objc.dlsym(new_handle, "app_init") orelse {
            _ = objc.dlclose(new_handle);
            _ = fs_util.unlink(temp_slice.ptr);
            return false;
        };
        const before_reload_sym = objc.dlsym(new_handle, "app_before_reload");
        const reload_sym = objc.dlsym(new_handle, "app_on_reload") orelse {
            _ = objc.dlclose(new_handle);
            _ = fs_util.unlink(temp_slice.ptr);
            return false;
        };
        const tick_sym = objc.dlsym(new_handle, "app_tick") orelse {
            _ = objc.dlclose(new_handle);
            _ = fs_util.unlink(temp_slice.ptr);
            return false;
        };
        const deinit_sym = objc.dlsym(new_handle, "app_deinit") orelse {
            _ = objc.dlclose(new_handle);
            _ = fs_util.unlink(temp_slice.ptr);
            return false;
        };
        const crash_rec_sym = objc.dlsym(new_handle, "app_dump_crash_recovery");

        const is_first_load = (self.handle == null);

        // Give every outgoing `.dylib` window instance a chance to serialize global state to JSON and release its resources
        if (!is_first_load) {
            if (self.app_before_reload) |before_fn| {
                for (contexts) |ctx| {
                    before_fn(ctx);
                }
            }
        }

        if (self.handle) |old_handle| {
            _ = objc.dlclose(old_handle);
        }
        if (!is_first_load and self.has_temp_path) {
            const old_path: [*:0]const u8 = @ptrCast(&self.loaded_temp_path);
            if (!std.mem.eql(u8, std.mem.sliceTo(old_path, 0), temp_slice)) {
                _ = fs_util.unlink(old_path);
            }
        }

        @memcpy(self.loaded_temp_path[0 .. temp_slice.len + 1], temp_slice[0 .. temp_slice.len + 1]);
        self.has_temp_path = true;
        self.handle = new_handle;
        self.last_mtime = mtime;

        self.app_init = @ptrCast(@alignCast(init_sym));
        self.app_before_reload = if (before_reload_sym) |s| @ptrCast(@alignCast(s)) else null;
        self.app_on_reload = @ptrCast(@alignCast(reload_sym));
        self.app_tick = @ptrCast(@alignCast(tick_sym));
        self.app_deinit = @ptrCast(@alignCast(deinit_sym));
        self.app_dump_crash_recovery = if (crash_rec_sym) |s| @ptrCast(@alignCast(s)) else null;

        if (is_first_load) {
            for (contexts) |ctx| {
                self.app_init.?(ctx);
            }
        } else {
            for (contexts) |ctx| {
                ctx.reload_count += 1;
                self.app_on_reload.?(ctx);
            }
            const first_hooks = if (contexts.len > 0) contexts[0].stateEntryCount() else 0;
            const first_gen = if (contexts.len > 0) contexts[0].reload_count else 0;
            const watch_name = std.fs.path.basename(std.mem.span(self.watch_path));
            std.debug.print(
                "[hot-reload] Reloaded {s} across {d} window(s) (gen #{d}, {d} useState hooks preserved)\n",
                .{ watch_name, contexts.len, first_gen, first_hooks },
            );
        }
        return true;
    }

    /// Initializes a newly created window instance against the already-loaded `.dylib`,
    /// or performs the initial load if no handle is open yet.
    pub fn initInstance(self: *HotDylib, ctx: *app_api.PlatformContext) bool {
        if (self.is_static) {
            self.app_init.?(ctx);
            return true;
        }
        if (self.handle == null) {
            return self.checkAndReload(ctx);
        }
        if (self.app_init) |init_fn| {
            init_fn(ctx);
            return true;
        }
        return false;
    }

    /// Tears down a single window instance without unloading the shared `.dylib` handle.
    pub fn deinitInstance(self: *HotDylib, ctx: *app_api.PlatformContext) void {
        if (self.app_deinit) |deinit_fn| {
            deinit_fn(ctx);
        }
    }

    /// Cleanly unloads any running instance and forces a cold reload from disk,
    /// invoking `app_init` rather than `app_on_reload` and without calling `app_before_reload`.
    pub fn reinitialize(self: *HotDylib, ctx: *app_api.PlatformContext) bool {
        if (self.is_static) {
            self.deinitInstance(ctx);
            return self.initInstance(ctx);
        }
        if (self.handle != null) {
            if (self.app_deinit) |deinit_fn| {
                deinit_fn(ctx);
            }
            _ = objc.dlclose(self.handle.?);
            self.handle = null;
        }
        // Keep cached dylib binary on disk to preserve XNU code-signature validation cache.
        self.has_temp_path = false;
        self.last_mtime = 0;
        return self.checkAndReload(ctx);
    }

    pub fn unloadMulti(self: *HotDylib, contexts: []const *app_api.PlatformContext) void {
        if (self.app_deinit) |deinit_fn| {
            for (contexts) |ctx| {
                deinit_fn(ctx);
            }
        }
        // Keep `self.handle` mapped and `/tmp/libeditor_app_hot_{pid}_{gen}.dylib` on disk at process exit
        // so Apple Instruments (`xctrace`) and macOS crash reporters can symbolicate all plugin frames.
        self.handle = null;
        self.has_temp_path = false;
    }

    pub fn unload(self: *HotDylib, ctx: *app_api.PlatformContext) void {
        const contexts = [_]*app_api.PlatformContext{ctx};
        self.unloadMulti(&contexts);
    }
};

test "static apps initialize each context, ignore reloads, and retain callbacks" {
    const Hooks = struct {
        fn init(ctx: *app_api.PlatformContext) callconv(.c) void {
            ctx.state_version += 1;
        }
        fn tick(ctx: *app_api.PlatformContext) callconv(.c) bool {
            return ctx.force_full_redraw;
        }
        fn deinit(ctx: *app_api.PlatformContext) callconv(.c) void {
            ctx.state_version += 10;
        }
    };
    var host = HotDylib.initStatic(.{ .init = Hooks.init, .tick = Hooks.tick, .deinit = Hooks.deinit });
    var a = app_api.PlatformContext{};
    var b = app_api.PlatformContext{};
    try std.testing.expect(host.initInstance(&a));
    try std.testing.expect(host.initInstance(&b));
    try std.testing.expectEqual(@as(u64, 1), a.state_version);
    try std.testing.expect(!host.checkAndReloadMulti(&.{ &a, &b }));
    try std.testing.expect(host.reinitialize(&a));
    try std.testing.expectEqual(@as(u64, 12), a.state_version);
    a.force_full_redraw = true;
    try std.testing.expect(host.app_tick.?(&a));
    host.unloadMulti(&.{ &a, &b });
    try std.testing.expectEqual(@as(u64, 22), a.state_version);
    try std.testing.expect(host.app_tick != null);
}
