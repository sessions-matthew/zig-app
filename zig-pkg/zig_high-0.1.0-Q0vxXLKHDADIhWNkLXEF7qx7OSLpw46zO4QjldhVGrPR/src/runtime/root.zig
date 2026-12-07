//! Ambient and explicit runtime context management for `zig-high`.
//! Coordinates lazy auto-boot of `std.Io.Threaded` & Boehm GC, thread-local arena overrides,
//! background `go(...)` task draining, and optional `app(runFn)` entry wrappers.

const std = @import("std");
const builtin = @import("builtin");
const config = @import("config");
const backends = @import("mem_backends");

threadlocal var tls_alloc_override: ?std.mem.Allocator = null;

var io_init_state: std.atomic.Value(u8) = .init(0); // 0=uninit, 1=initing, 2=ready
var custom_io: ?std.Io = null;
var lazy_threaded_ready: bool = false;
var lazy_threaded: std.Io.Threaded = undefined;
var stored_process_init: ?std.process.Init = null;

var bg_group: std.Io.Group = .init;
var bg_active: std.atomic.Value(bool) = .init(false);
var atexit_registered: std.atomic.Value(bool) = .init(false);

extern "c" fn atexit(func: *const fn () callconv(.c) void) c_int;

const darwin_env = struct {
    extern "c" fn _NSGetEnviron() *[*:null]?[*:0]u8;
};

/// Resolves the process environment lazily for child process spawning and `zhigh.env`.
pub fn defaultEnviron() std.process.Environ {
    if (stored_process_init) |p| return p.minimal.environ;
    if (comptime builtin.os.tag == .windows) return .{ .block = .global };
    if (comptime builtin.link_libc) {
        const raw: [*:null]?[*:0]u8 = if (comptime builtin.os.tag.isDarwin())
            darwin_env._NSGetEnviron().*
        else
            std.c.environ;
        var len: usize = 0;
        while (raw[len] != null) : (len += 1) {}
        return .{ .block = .{ .slice = raw[0..len :null] } };
    }
    if (std.Options.debug_threaded_io) |t| return t.environ.process_environ;
    return .empty;
}

fn atexitShutdown() callconv(.c) void {
    shutdown();
}

fn ensureAtexitRegistered() void {
    if (comptime builtin.is_test or !builtin.link_libc) return;
    if (!atexit_registered.swap(true, .acq_rel)) {
        _ = atexit(atexitShutdown);
    }
}

/// RAII scope guard returned by `withAllocator`. Restores the previous thread-local
/// allocator override when `deinit()` is called.
pub const AllocatorScope = struct {
    previous: ?std.mem.Allocator,

    pub fn deinit(self: AllocatorScope) void {
        tls_alloc_override = self.previous;
    }
};

/// Initializes the runtime from Zig 0.17's `std.process.Init`.
/// Optional in `.ambient` mode (runtime auto-boots lazily on first use).
pub fn init(process_init: std.process.Init) void {
    backends.ensureInit();
    stored_process_init = process_init;
    custom_io = process_init.io;
    io_init_state.store(2, .release);
}

/// Explicitly sets the ambient `std.Io` instance used by `defaultIo()`.
pub fn setIo(io: std.Io) void {
    backends.ensureInit();
    custom_io = io;
    io_init_state.store(2, .release);
}

/// Returns the stored `std.process.Init` if initialized via `runtime.init` or `runtime.app`.
pub fn processInit() ?std.process.Init {
    return stored_process_init;
}

/// Spawns a background task on the ambient runtime `Io.Group` (awaited automatically on `waitAll()` / `shutdown()`).
pub fn spawnBackground(comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) std.Io.ConcurrentError!void {
    const Args = @TypeOf(args);
    const Trampoline = struct {
        fn run(a: Args) void {
            onThreadEnter();
            _ = @as(std.Io.Cancelable!void, @call(.auto, function, a)) catch {};
        }
    };
    bg_active.store(true, .release);
    return bg_group.concurrent(defaultIo(), Trampoline.run, .{args});
}

/// Blocks until all tasks spawned via top-level `go(...)` have finished.
pub fn waitAll() void {
    if (bg_active.swap(false, .acq_rel)) {
        bg_group.await(defaultIo()) catch {};
    }
}

/// Drains background tasks and shuts down any lazily-created internal `std.Io.Threaded` runtime.
pub fn shutdown() void {
    waitAll();
    if (lazy_threaded_ready) {
        lazy_threaded.deinit();
        lazy_threaded_ready = false;
    }
    custom_io = null;
    stored_process_init = null;
    io_init_state.store(0, .release);
}

/// Temporarily overrides the thread-local ambient allocator (e.g., for a `ScopedArena`).
pub fn withAllocator(alloc: std.mem.Allocator) AllocatorScope {
    const prev = tls_alloc_override;
    tls_alloc_override = alloc;
    return .{ .previous = prev };
}

/// Must be called at the entry point of newly spawned worker OS threads.
pub fn onThreadEnter() void {
    backends.ensureThreadRegistered();
}

/// Returns the active ambient allocator (thread-local override if set, else the configured backend).
pub fn defaultAllocator() std.mem.Allocator {
    if (tls_alloc_override) |a| return a;
    backends.ensureThreadRegistered();
    return backends.allocator();
}

/// Returns the active pointer-free/atomic allocator (under Boehm GC, uses `GC_malloc_atomic`).
pub fn atomicAllocator() std.mem.Allocator {
    if (tls_alloc_override) |a| return a;
    backends.ensureThreadRegistered();
    return backends.atomicAllocator();
}

/// Returns the active `std.Io` instance for concurrency and I/O.
/// Lazily initializes `std.Io.Threaded` in a thread-safe manner if `runtime.init` wasn't called.
pub fn defaultIo() std.Io {
    if (custom_io) |io| return io;
    if (builtin.is_test) return std.testing.io;

    if (io_init_state.load(.acquire) == 2) {
        if (custom_io) |io| return io;
        if (lazy_threaded_ready) return lazy_threaded.io();
    }

    while (true) {
        const prev = io_init_state.cmpxchgWeak(0, 1, .acq_rel, .acquire);
        if (prev == null) {
            backends.ensureInit();
            lazy_threaded = std.Io.Threaded.init(backends.allocator(), .{
                .environ = defaultEnviron(),
            });
            lazy_threaded_ready = true;
            ensureAtexitRegistered();
            io_init_state.store(2, .release);
            return lazy_threaded.io();
        }
        if (prev.? == 2) {
            if (custom_io) |io| return io;
            if (lazy_threaded_ready) return lazy_threaded.io();
        }
        std.atomic.spinLoopHint();
    }
}

/// Invokes a user `main` function supporting `fn () void`, `fn () !void`, `fn () u8`, `fn () !u8`,
/// or `fn (std.process.Init) ...`, returning the process exit code.
pub fn invokeUserMain(comptime user_main: anytype, proc_init: std.process.Init) !u8 {
    const fn_info = @typeInfo(@TypeOf(user_main)).@"fn";
    const Ret = fn_info.return_type.?;
    const is_eu = @typeInfo(Ret) == .error_union;
    const Payload = if (is_eu) @typeInfo(Ret).error_union.payload else Ret;

    if (fn_info.param_types.len == 0) {
        if (is_eu) {
            const res = try user_main();
            return if (Payload == u8) res else 0;
        } else {
            const res = user_main();
            return if (Payload == u8) res else 0;
        }
    } else {
        if (is_eu) {
            const res = try user_main(proc_init);
            return if (Payload == u8) res else 0;
        } else {
            const res = user_main(proc_init);
            return if (Payload == u8) res else 0;
        }
    }
}

/// Wraps a high-level `run` entry function into a standard Zig 0.17 `pub fn main(std.process.Init) !u8`.
/// Automatically binds `runtime.init`, drains background `go(...)` tasks, and cleans up on exit.
pub fn app(comptime run_fn: anytype) fn (std.process.Init) anyerror!u8 {
    return struct {
        fn mainWrapper(proc_init: std.process.Init) anyerror!u8 {
            init(proc_init);
            defer shutdown();
            const code = try invokeUserMain(run_fn, proc_init);
            waitAll();
            return code;
        }
    }.mainWrapper;
}
