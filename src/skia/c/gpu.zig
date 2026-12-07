//! SkiaSharp C API Ganesh GPU context functions (`gr_context.h`).

const t = @import("types.zig");
const abi = @import("abi.zig");

pub const gr_recording_context_unref = abi.bind("gr_recording_context_unref", fn (context: *t.gr_recording_context_t) callconv(.c) void);
pub const gr_direct_context_make_metal = abi.bind("gr_direct_context_make_metal", fn (device: *anyopaque, queue: *anyopaque) callconv(.c) ?*t.gr_direct_context_t);
pub const gr_direct_context_make_gl = abi.bind("gr_direct_context_make_gl", fn (gl_interface: ?*anyopaque) callconv(.c) ?*t.gr_direct_context_t);

pub const gr_gl_framebufferinfo_t = extern struct {
    fFBOID: c_uint,
    fFormat: c_uint,
    fProtected: bool = false,
};

pub const gr_backendrendertarget_new_gl = abi.bind("gr_backendrendertarget_new_gl", fn (
    width: c_int,
    height: c_int,
    samples: c_int,
    stencils: c_int,
    glInfo: *const gr_gl_framebufferinfo_t,
) callconv(.c) ?*t.gr_backendrendertarget_t);

pub const gr_backendrendertarget_delete = abi.bind("gr_backendrendertarget_delete", fn (
    target: *t.gr_backendrendertarget_t,
) callconv(.c) void);

pub const gr_direct_context_flush = abi.bind("gr_direct_context_flush", fn (context: *t.gr_direct_context_t) callconv(.c) void);
pub const gr_direct_context_submit = abi.bind("gr_direct_context_submit", fn (context: *t.gr_direct_context_t, syncCpu: bool) callconv(.c) bool);
pub const gr_direct_context_flush_and_submit = abi.bind("gr_direct_context_flush_and_submit", fn (context: *t.gr_direct_context_t, syncCpu: bool) callconv(.c) void);
pub const gr_direct_context_flush_surface = abi.bind("gr_direct_context_flush_surface", fn (context: *t.gr_direct_context_t, surface: *t.sk_surface_t) callconv(.c) void);
pub const gr_direct_context_set_resource_cache_limit = abi.bind("gr_direct_context_set_resource_cache_limit", fn (context: *t.gr_direct_context_t, maxResourceBytes: usize) callconv(.c) void);
pub const gr_direct_context_get_resource_cache_usage = abi.bind("gr_direct_context_get_resource_cache_usage", fn (context: *t.gr_direct_context_t, maxResources: *c_int, maxResourceBytes: *usize) callconv(.c) void);
pub const gr_direct_context_purge_unlocked_resources = abi.bind("gr_direct_context_purge_unlocked_resources", fn (context: *t.gr_direct_context_t, scratchResourcesOnly: bool) callconv(.c) void);
pub const gr_direct_context_perform_deferred_cleanup = abi.bind("gr_direct_context_perform_deferred_cleanup", fn (context: *t.gr_direct_context_t, ms: c_longlong) callconv(.c) void);
pub const gr_direct_context_free_gpu_resources = abi.bind("gr_direct_context_free_gpu_resources", fn (context: *t.gr_direct_context_t) callconv(.c) void);
pub const gr_direct_context_reset_context = abi.bind("gr_direct_context_reset_context", fn (context: *t.gr_direct_context_t, state: u32) callconv(.c) void);
pub const gr_direct_context_release_resources_and_abandon_context = abi.bind("gr_direct_context_release_resources_and_abandon_context", fn (context: *t.gr_direct_context_t) callconv(.c) void);
