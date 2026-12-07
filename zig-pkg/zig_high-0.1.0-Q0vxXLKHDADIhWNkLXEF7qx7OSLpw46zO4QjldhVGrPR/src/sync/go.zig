//! Structured Go-style `WaitGroup`, `ErrGroup`, and ambient `go` / `waitAll`
//! built atop Zig 0.17 `std.Io.Group` with automatic Boehm GC worker-thread registration.

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const func = @import("func");

pub const WaitGroup = struct {
    group: std.Io.Group = .init,

    pub fn init() WaitGroup {
        return .{};
    }

    fn spawnImpl(self: *WaitGroup, io: std.Io, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) std.Io.ConcurrentError!void {
        const Args = @TypeOf(args);
        const Trampoline = struct {
            fn run(a: Args) void {
                runtime.onThreadEnter();
                _ = @as(std.Io.Cancelable!void, @call(.auto, function, a)) catch {};
            }
        };
        return self.group.concurrent(io, Trampoline.run, .{args});
    }

    fn spawnFnImpl(self: *WaitGroup, io: std.Io, callable: anytype) std.Io.ConcurrentError!void {
        const stored = func.traits.toStored(callable);
        const C = @TypeOf(stored);
        const Trampoline = struct {
            fn run(c: C) void {
                runtime.onThreadEnter();
                const R = func.traits.ReturnType0(C);
                if (comptime @typeInfo(R) == .error_union) {
                    _ = func.traits.call0(c) catch {};
                } else {
                    _ = func.traits.call0(c);
                }
            }
        };
        return self.group.concurrent(io, Trampoline.run, .{stored});
    }

    pub const go = if (config.is_ambient) struct {
        pub fn go(
            self: *WaitGroup,
            comptime function: anytype,
            args: std.meta.ArgsTuple(@TypeOf(function)),
        ) if (config.oom_panics) void else std.Io.ConcurrentError!void {
            const res = self.spawnImpl(runtime.defaultIo(), function, args);
            if (comptime config.oom_panics) {
                res catch |err| @panic(@errorName(err));
            } else {
                return res;
            }
        }
    }.go else struct {
        pub fn go(
            self: *WaitGroup,
            io: std.Io,
            comptime function: anytype,
            args: std.meta.ArgsTuple(@TypeOf(function)),
        ) std.Io.ConcurrentError!void {
            return self.spawnImpl(io, function, args);
        }
    }.go;

    /// Spawns any 0-arg callable (`func.bind`, `func.Fn`, `func.Lam`, compiler lambda, or fn ptr) on this `WaitGroup`.
    pub const goFn = if (config.is_ambient) struct {
        pub fn goFn(
            self: *WaitGroup,
            callable: anytype,
        ) if (config.oom_panics) void else std.Io.ConcurrentError!void {
            const res = self.spawnFnImpl(runtime.defaultIo(), callable);
            if (comptime config.oom_panics) {
                res catch |err| @panic(@errorName(err));
            } else {
                return res;
            }
        }
    }.goFn else struct {
        pub fn goFn(
            self: *WaitGroup,
            io: std.Io,
            callable: anytype,
        ) std.Io.ConcurrentError!void {
            return self.spawnFnImpl(io, callable);
        }
    }.goFn;

    pub const spawn = WaitGroup.goFn;

    pub const wait = if (config.is_ambient) struct {
        pub fn wait(self: *WaitGroup) if (config.oom_panics) void else std.Io.Cancelable!void {
            const res = self.group.await(runtime.defaultIo());
            if (comptime config.oom_panics) {
                res catch {};
            } else {
                return res;
            }
        }
    }.wait else struct {
        pub fn wait(self: *WaitGroup, io: std.Io) std.Io.Cancelable!void {
            return self.group.await(io);
        }
    }.wait;

    pub const cancel = if (config.is_ambient) struct {
        pub fn cancel(self: *WaitGroup) void {
            self.group.cancel(runtime.defaultIo());
        }
    }.cancel else struct {
        pub fn cancel(self: *WaitGroup, io: std.Io) void {
            self.group.cancel(io);
        }
    }.cancel;

    /// Spawns a background coordinator that awaits this `WaitGroup` and closes `ch` automatically.
    pub const closeWhenDone = if (config.is_ambient) struct {
        pub fn closeWhenDone(self: *WaitGroup, ch: anytype) void {
            const Ch = @TypeOf(ch);
            const closer = struct {
                fn run(wg: *WaitGroup, c: Ch) void {
                    wg.group.await(runtime.defaultIo()) catch {};
                    c.close();
                }
            }.run;
            runtime.spawnBackground(closer, .{ self, ch }) catch |err| @panic(@errorName(err));
        }
    }.closeWhenDone else struct {
        pub fn closeWhenDone(self: *WaitGroup, io: std.Io, ch: anytype) std.Io.ConcurrentError!void {
            const Ch = @TypeOf(ch);
            const closer = struct {
                fn run(wg: *WaitGroup, target_io: std.Io, c: Ch) void {
                    wg.group.await(target_io) catch {};
                    c.close(target_io);
                }
            }.run;
            return runtime.spawnBackground(closer, .{ self, io, ch });
        }
    }.closeWhenDone;
};

/// Spawns a background goroutine on the ambient runtime (awaited by `waitAll()` or app exit).
pub fn go(comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) if (config.oom_panics) void else std.Io.ConcurrentError!void {
    config.assertAmbient("sync.go");
    const res = runtime.spawnBackground(function, args);
    if (comptime config.oom_panics) {
        res catch |err| @panic(@errorName(err));
    } else {
        return res;
    }
}

/// Spawns a background goroutine on the ambient runtime from a 0-arg closure (`bind`, `Fn`, `lam`, fn ptr).
pub fn goFn(callable: anytype) if (config.oom_panics) void else std.Io.ConcurrentError!void {
    config.assertAmbient("sync.goFn");
    const stored = func.traits.toStored(callable);
    const C = @TypeOf(stored);
    const Trampoline = struct {
        fn run(c: C) void {
            const R = func.traits.ReturnType0(C);
            if (comptime @typeInfo(R) == .error_union) {
                _ = func.traits.call0(c) catch {};
            } else {
                _ = func.traits.call0(c);
            }
        }
    };
    const res = runtime.spawnBackground(Trampoline.run, .{stored});
    if (comptime config.oom_panics) {
        res catch |err| @panic(@errorName(err));
    } else {
        return res;
    }
}

pub const spawn = goFn;

/// Blocks until all tasks spawned via top-level `go(...)` or `closeWhenDone(...)` finish.
pub fn waitAll() void {
    runtime.waitAll();
}

/// Concurrent task group that captures the first non-cancellation error across all tasks.
pub const ErrGroup = struct {
    group: std.Io.Group = .init,
    err_mutex: std.Io.Mutex = .init,
    first_err: ?anyerror = null,

    pub fn init() ErrGroup {
        return .{};
    }

    fn spawnImpl(self: *ErrGroup, io: std.Io, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) std.Io.ConcurrentError!void {
        const Args = @TypeOf(args);
        const Trampoline = struct {
            fn run(eg: *ErrGroup, target_io: std.Io, a: Args) void {
                runtime.onThreadEnter();
                @call(.auto, function, a) catch |err| {
                    if (err == error.Canceled) return;
                    eg.err_mutex.lockUncancelable(target_io);
                    defer eg.err_mutex.unlock(target_io);
                    if (eg.first_err == null) eg.first_err = err;
                };
            }
        };
        return self.group.concurrent(io, Trampoline.run, .{ self, io, args });
    }

    fn spawnFnImpl(self: *ErrGroup, io: std.Io, callable: anytype) std.Io.ConcurrentError!void {
        const stored = func.traits.toStored(callable);
        const C = @TypeOf(stored);
        const Trampoline = struct {
            fn run(eg: *ErrGroup, target_io: std.Io, c: C) void {
                runtime.onThreadEnter();
                const R = func.traits.ReturnType0(C);
                if (comptime @typeInfo(R) == .error_union) {
                    func.traits.call0(c) catch |err| {
                        if (err == error.Canceled) return;
                        eg.err_mutex.lockUncancelable(target_io);
                        defer eg.err_mutex.unlock(target_io);
                        if (eg.first_err == null) eg.first_err = err;
                    };
                } else {
                    _ = func.traits.call0(c);
                }
            }
        };
        return self.group.concurrent(io, Trampoline.run, .{ self, io, stored });
    }

    pub const goFn = if (config.is_ambient) struct {
        pub fn goFn(
            self: *ErrGroup,
            callable: anytype,
        ) if (config.oom_panics) void else std.Io.ConcurrentError!void {
            const res = self.spawnFnImpl(runtime.defaultIo(), callable);
            if (comptime config.oom_panics) {
                res catch |err| @panic(@errorName(err));
            } else {
                return res;
            }
        }
    }.goFn else struct {
        pub fn goFn(
            self: *ErrGroup,
            io: std.Io,
            callable: anytype,
        ) std.Io.ConcurrentError!void {
            return self.spawnFnImpl(io, callable);
        }
    }.goFn;

    pub const spawn = ErrGroup.goFn;

    pub const go = if (config.is_ambient) struct {
        pub fn go(
            self: *ErrGroup,
            comptime function: anytype,
            args: std.meta.ArgsTuple(@TypeOf(function)),
        ) if (config.oom_panics) void else std.Io.ConcurrentError!void {
            const res = self.spawnImpl(runtime.defaultIo(), function, args);
            if (comptime config.oom_panics) {
                res catch |err| @panic(@errorName(err));
            } else {
                return res;
            }
        }
    }.go else struct {
        pub fn go(
            self: *ErrGroup,
            io: std.Io,
            comptime function: anytype,
            args: std.meta.ArgsTuple(@TypeOf(function)),
        ) std.Io.ConcurrentError!void {
            return self.spawnImpl(io, function, args);
        }
    }.go;

    pub const wait = if (config.is_ambient) struct {
        pub fn wait(self: *ErrGroup) anyerror!void {
            try self.group.await(runtime.defaultIo());
            if (self.first_err) |e| return e;
        }
    }.wait else struct {
        pub fn wait(self: *ErrGroup, io: std.Io) anyerror!void {
            try self.group.await(io);
            if (self.first_err) |e| return e;
        }
    }.wait;

    pub const cancel = if (config.is_ambient) struct {
        pub fn cancel(self: *ErrGroup) void {
            self.group.cancel(runtime.defaultIo());
        }
    }.cancel else struct {
        pub fn cancel(self: *ErrGroup, io: std.Io) void {
            self.group.cancel(io);
        }
    }.cancel;
};
