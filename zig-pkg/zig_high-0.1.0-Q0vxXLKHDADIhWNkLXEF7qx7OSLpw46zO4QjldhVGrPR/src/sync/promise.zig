//! JS/Kotlin-style `Future(T)`, `Promise`, and one-liner `all(.{ ... })` concurrent runner.

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const func = @import("func");

pub fn Future(comptime T: type) type {
    return struct {
        const Self = @This();

        raw: std.Io.Future(T),

        pub const await = if (config.is_ambient) struct {
            pub fn await(self: *Self) T {
                return self.raw.await(runtime.defaultIo());
            }
        }.await else struct {
            pub fn await(self: *Self, io: std.Io) T {
                return self.raw.await(io);
            }
        }.await;

        pub const cancel = if (config.is_ambient) struct {
            pub fn cancel(self: *Self) T {
                return self.raw.cancel(runtime.defaultIo());
            }
        }.cancel else struct {
            pub fn cancel(self: *Self, io: std.Io) T {
                return self.raw.cancel(io);
            }
        }.cancel;
    };
}

pub const Promise = struct {
    fn spawnImpl(
        io: std.Io,
        comptime function: anytype,
        args: std.meta.ArgsTuple(@TypeOf(function)),
    ) std.Io.ConcurrentError!Future(@typeInfo(@TypeOf(function)).@"fn".return_type.?) {
        const Ret = @typeInfo(@TypeOf(function)).@"fn".return_type.?;
        const Args = @TypeOf(args);
        const Trampoline = struct {
            fn run(a: Args) Ret {
                runtime.onThreadEnter();
                return @call(.auto, function, a);
            }
        };
        return .{ .raw = try io.concurrent(Trampoline.run, .{args}) };
    }

    pub const spawn = if (config.is_ambient) struct {
        pub fn spawn(
            comptime function: anytype,
            args: std.meta.ArgsTuple(@TypeOf(function)),
        ) if (config.oom_panics)
            Future(@typeInfo(@TypeOf(function)).@"fn".return_type.?)
        else
            std.Io.ConcurrentError!Future(@typeInfo(@TypeOf(function)).@"fn".return_type.?) {
            const res = spawnImpl(runtime.defaultIo(), function, args);
            if (comptime config.oom_panics) {
                return res catch |err| @panic(@errorName(err));
            } else {
                return res;
            }
        }
    }.spawn else struct {
        pub fn spawn(
            io: std.Io,
            comptime function: anytype,
            args: std.meta.ArgsTuple(@TypeOf(function)),
        ) std.Io.ConcurrentError!Future(@typeInfo(@TypeOf(function)).@"fn".return_type.?) {
            return spawnImpl(io, function, args);
        }
    }.spawn;

    fn spawnFnImpl(
        io: std.Io,
        callable: anytype,
    ) std.Io.ConcurrentError!Future(func.traits.ReturnType0(func.traits.StoredFn(@TypeOf(callable)))) {
        const stored = func.traits.toStored(callable);
        const C = @TypeOf(stored);
        const Ret = func.traits.ReturnType0(C);
        const Trampoline = struct {
            fn run(c: C) Ret {
                runtime.onThreadEnter();
                return func.traits.call0(c);
            }
        };
        return .{ .raw = try io.concurrent(Trampoline.run, .{stored}) };
    }

    pub const spawnFn = if (config.is_ambient) struct {
        pub fn spawnFn(
            callable: anytype,
        ) if (config.oom_panics)
            Future(func.traits.ReturnType0(func.traits.StoredFn(@TypeOf(callable))))
        else
            std.Io.ConcurrentError!Future(func.traits.ReturnType0(func.traits.StoredFn(@TypeOf(callable)))) {
            const res = spawnFnImpl(runtime.defaultIo(), callable);
            if (comptime config.oom_panics) {
                return res catch |err| @panic(@errorName(err));
            } else {
                return res;
            }
        }
    }.spawnFn else struct {
        pub fn spawnFn(
            io: std.Io,
            callable: anytype,
        ) std.Io.ConcurrentError!Future(func.traits.ReturnType0(func.traits.StoredFn(@TypeOf(callable)))) {
            return spawnFnImpl(io, callable);
        }
    }.spawnFn;

    pub const all = if (config.is_ambient) struct {
        pub fn all(comptime T: type, comptime N: usize, futures: *[N]Future(T)) [N]T {
            var results: [N]T = undefined;
            for (futures, 0..) |*f, i| {
                results[i] = f.await();
            }
            return results;
        }
    }.all else struct {
        pub fn all(io: std.Io, comptime T: type, comptime N: usize, futures: *[N]Future(T)) [N]T {
            var results: [N]T = undefined;
            for (futures, 0..) |*f, i| {
                results[i] = f.await(io);
            }
            return results;
        }
    }.all;
};

fn TaskReturnType(comptime TaskType: type) type {
    return switch (@typeInfo(TaskType)) {
        .@"fn" => |f| f.return_type.?,
        .@"struct" => |st| if (st.is_tuple)
            @typeInfo(@TypeOf(@as(st.field_types[0], undefined))).@"fn".return_type.?
        else
            func.traits.ReturnType0(TaskType),
        .pointer => |p| switch (@typeInfo(p.child)) {
            .@"fn" => |f| f.return_type.?,
            else => @compileError("all() pointer task must be a function pointer"),
        },
        else => @compileError("all() tasks must be functions, .{ fn, args_tuple }, or 0-arg callables"),
    };
}

fn AllReturnType(comptime TasksTuple: type) type {
    const field_types = @typeInfo(TasksTuple).@"struct".field_types;
    if (field_types.len == 0) return [0]void;
    const FirstRet = TaskReturnType(field_types[0]);
    var all_same = true;
    inline for (field_types[1..]) |ft| {
        if (TaskReturnType(ft) != FirstRet) all_same = false;
    }
    if (all_same) return [field_types.len]FirstRet;
    var types: [field_types.len]type = undefined;
    inline for (field_types, 0..) |ft, i| {
        types[i] = TaskReturnType(ft);
    }
    return @Tuple(&types);
}

fn allImpl(io_opt: if (config.is_explicit) std.Io else void, tasks: anytype) std.Io.ConcurrentError!AllReturnType(@TypeOf(tasks)) {
    const TasksType = @TypeOf(tasks);
    const st = @typeInfo(TasksType).@"struct";
    const ResType = AllReturnType(TasksType);

    const FutTuple = comptime blk: {
        var fut_types: [st.field_types.len]type = undefined;
        for (st.field_types, 0..) |ft, i| {
            fut_types[i] = Future(TaskReturnType(ft));
        }
        break :blk @Tuple(&fut_types);
    };
    var futures: FutTuple = undefined;

    inline for (st.field_names, 0..) |fname, i| {
        const entry = @field(tasks, fname);
        const io_target = if (config.is_ambient) runtime.defaultIo() else io_opt;
        futures[i] = switch (@typeInfo(@TypeOf(entry))) {
            .@"fn" => try Promise.spawnImpl(io_target, entry, .{}),
            .@"struct" => |entry_st| if (entry_st.is_tuple)
                try Promise.spawnImpl(io_target, entry[0], entry[1])
            else
                try Promise.spawnFnImpl(io_target, entry),
            .pointer => try Promise.spawnFnImpl(io_target, entry),
            else => unreachable,
        };
    }

    var results: ResType = undefined;
    inline for (st.field_names, 0..) |_, i| {
        results[i] = if (config.is_ambient) futures[i].await() else futures[i].await(io_opt);
    }
    return results;
}

/// Spawns all tasks in a tuple (each `fn`, `.{ fn, args }`, or 0-arg callable/closure) concurrently,
/// awaits them, and returns `[N]Ret` (if homogeneous) or a tuple of results (if heterogeneous).
pub const all = if (config.is_ambient) struct {
    pub fn all(tasks: anytype) if (config.oom_panics) AllReturnType(@TypeOf(tasks)) else std.Io.ConcurrentError!AllReturnType(@TypeOf(tasks)) {
        const res = allImpl({}, tasks);
        if (comptime config.oom_panics) {
            return res catch |err| @panic(@errorName(err));
        } else {
            return res;
        }
    }
}.all else struct {
    pub fn all(io: std.Io, tasks: anytype) std.Io.ConcurrentError!AllReturnType(@TypeOf(tasks)) {
        return allImpl(io, tasks);
    }
}.all;

/// Spawns a single 0-arg closure/callable concurrently and returns `Future(Ret)`.
pub const future = Promise.spawnFn;

fn CallableReturnType(comptime T: type) type {
    return func.traits.ReturnType0(func.traits.StoredFn(T));
}

fn AllFnReturnType(comptime TasksTuple: type) type {
    const field_types = @typeInfo(TasksTuple).@"struct".field_types;
    if (field_types.len == 0) return [0]void;
    const FirstRet = CallableReturnType(field_types[0]);
    var all_same = true;
    inline for (field_types[1..]) |ft| {
        if (CallableReturnType(ft) != FirstRet) all_same = false;
    }
    if (all_same) return [field_types.len]FirstRet;
    var types: [field_types.len]type = undefined;
    inline for (field_types, 0..) |ft, i| {
        types[i] = CallableReturnType(ft);
    }
    return @Tuple(&types);
}

fn allFnImpl(io_opt: if (config.is_explicit) std.Io else void, tasks: anytype) std.Io.ConcurrentError!AllFnReturnType(@TypeOf(tasks)) {
    const TasksType = @TypeOf(tasks);
    const st = @typeInfo(TasksType).@"struct";
    const ResType = AllFnReturnType(TasksType);

    const FutTuple = comptime blk: {
        var fut_types: [st.field_types.len]type = undefined;
        for (st.field_types, 0..) |ft, i| {
            fut_types[i] = Future(CallableReturnType(ft));
        }
        break :blk @Tuple(&fut_types);
    };
    var futures: FutTuple = undefined;

    const io_target = if (config.is_ambient) runtime.defaultIo() else io_opt;
    inline for (st.field_names, 0..) |fname, i| {
        futures[i] = try Promise.spawnFnImpl(io_target, @field(tasks, fname));
    }

    var results: ResType = undefined;
    inline for (st.field_names, 0..) |_, i| {
        results[i] = if (config.is_ambient) futures[i].await() else futures[i].await(io_opt);
    }
    return results;
}

/// Spawns all 0-arg runtime closures/callables (`bind`, `Fn`, `lam`, fn ptrs) in a tuple concurrently and awaits them.
pub const allFn = if (config.is_ambient) struct {
    pub fn allFn(tasks: anytype) if (config.oom_panics) AllFnReturnType(@TypeOf(tasks)) else std.Io.ConcurrentError!AllFnReturnType(@TypeOf(tasks)) {
        const res = allFnImpl({}, tasks);
        if (comptime config.oom_panics) {
            return res catch |err| @panic(@errorName(err));
        } else {
            return res;
        }
    }
}.allFn else struct {
    pub fn allFn(io: std.Io, tasks: anytype) std.Io.ConcurrentError!AllFnReturnType(@TypeOf(tasks)) {
        return allFnImpl(io, tasks);
    }
}.allFn;
