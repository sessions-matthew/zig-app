//! First-class 16-byte GC closures (`Fn(Sig)`) with atomic/scannable escaping heap environments,
//! zero-allocation stack borrowing (`borrowFn`), stateless wrapping (`fnOf`),
//! positional tuple unpacking, and automatic signature inference.

const std = @import("std");
const config = @import("config");
const mem = @import("mem");
const traits = @import("traits.zig");

/// First-class type-erased closure matching signature `Sig` (e.g. `fn (i64) i64`).
/// - Under `-Dmem=gc` (default): strictly **16 bytes** (`{ ctx, thunk }` — two CPU registers
///   like Go `func` values), routing pointer-free envs to `GC_malloc_atomic` and scannable
///   envs to `GC_malloc`.
/// - Under non-GC / explicit backends (`-Dmem=std` / `mimalloc`): carries `drop_fn` so `.deinit(alloc)`
///   frees captured heap state with exact type size & alignment.
pub fn Fn(comptime Sig: type) type {
    const info = switch (@typeInfo(Sig)) {
        .@"fn" => |f| f,
        else => @compileError("Fn(Sig) expects a function signature type like `fn (i64) i64`, found " ++ @typeName(Sig)),
    };
    if (info.is_generic or info.return_type == null) {
        @compileError("Fn(Sig) requires a concrete non-generic function signature");
    }

    const Ret = info.return_type.?;
    const Args = std.meta.ArgsTuple(Sig);
    const DropFnPtr = if (config.has_gc) void else ?*const fn (?*anyopaque, ?std.mem.Allocator) void;

    return struct {
        const Self = @This();
        pub const Signature = Sig;
        pub const Return = Ret;
        pub const ArgsTuple = Args;
        pub const is_zhigh_fn = true;

        pub fn __zhigh_can_coerce(comptime Src: type, comptime _: bool) bool {
            if (!(config.is_ambient and config.oom_panics)) return false;
            if (Src == Self) return false;
            return switch (@typeInfo(Src)) {
                .@"fn" => true,
                .pointer => |p| p.size == .one and @typeInfo(p.child) == .@"fn",
                .@"struct" => !@hasDecl(Src, "is_zhigh_fn") and traits.isCallableStruct(Src),
                else => false,
            };
        }

        pub const __zhigh_from_runtime = if (config.is_ambient and config.oom_panics) Self.from else {};

        ctx: ?*anyopaque = null,
        thunk: *const fn (?*anyopaque, Args) Ret,
        drop_fn: DropFnPtr = if (config.has_gc) {} else null,

        pub fn isStateless(self: Self) bool {
            return self.ctx == null;
        }

        pub fn ownsEnv(self: Self) bool {
            if (comptime config.has_gc) return self.ctx != null;
            return self.drop_fn != null;
        }

        /// Deterministic cleanup helper (no-op on `drop_fn` when Boehm GC manages lifetime).
        pub fn deinitWithAlloc(self: *Self, explicit_alloc: ?std.mem.Allocator) void {
            if (comptime !config.has_gc) {
                if (self.drop_fn) |df| {
                    df(self.ctx, explicit_alloc);
                }
                self.drop_fn = null;
            }
            self.ctx = null;
        }

        pub const deinit = if (config.is_ambient) struct {
            pub fn deinit(self: *Self) void {
                self.deinitWithAlloc(null);
            }
        }.deinit else struct {
            pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
                self.deinitWithAlloc(alloc);
            }
        }.deinit;

        pub inline fn callArgs(self: Self, args: Args) Ret {
            return self.thunk(self.ctx, args);
        }

        pub const call = switch (info.param_types.len) {
            0 => struct {
                pub inline fn call(self: Self) Ret {
                    return self.thunk(self.ctx, .{});
                }
            }.call,
            1 => struct {
                const P0 = info.param_types[0].?;
                pub inline fn call(self: Self, a: P0) Ret {
                    return self.thunk(self.ctx, .{a});
                }
            }.call,
            2 => struct {
                const P0 = info.param_types[0].?;
                const P1 = info.param_types[1].?;
                pub inline fn call(self: Self, a: P0, b: P1) Ret {
                    return self.thunk(self.ctx, .{ a, b });
                }
            }.call,
            3 => struct {
                const P0 = info.param_types[0].?;
                const P1 = info.param_types[1].?;
                const P2 = info.param_types[2].?;
                pub inline fn call(self: Self, a: P0, b: P1, c: P2) Ret {
                    return self.thunk(self.ctx, .{ a, b, c });
                }
            }.call,
            4 => struct {
                const P0 = info.param_types[0].?;
                const P1 = info.param_types[1].?;
                const P2 = info.param_types[2].?;
                const P3 = info.param_types[3].?;
                pub inline fn call(self: Self, a: P0, b: P1, c: P2, d: P3) Ret {
                    return self.thunk(self.ctx, .{ a, b, c, d });
                }
            }.call,
            else => struct {
                pub inline fn call(self: Self, args: Args) Ret {
                    return self.thunk(self.ctx, args);
                }
            }.call,
        };

        /// Returns a zero-alloc no-op closure (only valid when `Return == void`).
        pub fn noop() Self {
            if (comptime Ret != void) {
                @compileError("Fn.noop() is only valid for `void` return signatures");
            }
            const Trampoline = struct {
                fn run(_: ?*anyopaque, _: Args) void {}
            };
            return .{ .ctx = null, .thunk = Trampoline.run };
        }

        inline fn callStructPtr(comptime C: type, obj: *const C, args: Args) Ret {
            if (comptime @hasDecl(C, "callArgs")) {
                return obj.callArgs(args);
            }
            if (comptime @hasDecl(C, "call")) {
                const cinfo = @typeInfo(@TypeOf(C.call)).@"fn";
                if (comptime cinfo.param_types.len > 0 and cinfo.param_types[0] != null and @typeInfo(cinfo.param_types[0].?) == .pointer) {
                    return @call(.auto, C.call, traits.prependArg(obj, args));
                }
                return @call(.auto, C.call, traits.prependArg(obj.*, args));
            }
            const f = comptime traits.extractFn(C);
            return @call(.auto, f, args);
        }

        /// Wraps a bare `fn`, `*const fn`, existing `Fn(Sig)`, or 0-byte callable struct
        /// (`Lam`, `op`, or `struct { pub fn _(...) ... }{}`) without heap allocation.
        pub fn of(callable: anytype) Self {
            const C = @TypeOf(callable);
            if (comptime C == Self) return callable;

            switch (@typeInfo(C)) {
                .@"fn" => {
                    const fp: *const C = &callable;
                    const Trampoline = struct {
                        fn run(_: ?*anyopaque, args: Args) Ret {
                            return @call(.auto, fp, args);
                        }
                    };
                    return .{ .ctx = null, .thunk = Trampoline.run };
                },
                .pointer => |p| {
                    if (@typeInfo(p.child) != .@"fn") {
                        @compileError("Fn.of expects a function, function pointer, or 0-byte callable struct");
                    }
                    const Trampoline = struct {
                        fn run(raw: ?*anyopaque, args: Args) Ret {
                            const f: C = @ptrCast(@alignCast(raw.?));
                            return @call(.auto, f, args);
                        }
                    };
                    return .{ .ctx = @ptrCast(@constCast(callable)), .thunk = Trampoline.run };
                },
                .@"struct" => {
                    if (comptime @sizeOf(C) != 0) {
                        @compileError("Stateful callable `" ++ @typeName(C) ++ "` requires `Fn.borrow(&state, fn)` or `Fn.closure(env, fn)`");
                    }
                    if (comptime !traits.isCallableStruct(C)) {
                        @compileError("Struct `" ++ @typeName(C) ++ "` must declare `pub fn _(...)` or `call`");
                    }
                    const Trampoline = struct {
                        fn run(_: ?*anyopaque, args: Args) Ret {
                            const c: C = .{};
                            return callStructPtr(C, &c, args);
                        }
                    };
                    return .{ .ctx = null, .thunk = Trampoline.run };
                },
                else => @compileError("Unsupported type for Fn.of: " ++ @typeName(C)),
            }
        }

        /// Zero-allocation borrowed closure referencing caller-owned state via `env_ptr`.
        /// Accepts a bare `fn` or `struct { pub fn _(...) ... }` body type.
        pub fn borrow(env_ptr: anytype, comptime body: anytype) Self {
            const Ptr = @TypeOf(env_ptr);
            const pinfo = switch (@typeInfo(Ptr)) {
                .pointer => |p| p,
                else => @compileError("Fn.borrow expects a pointer to captured environment, found " ++ @typeName(Ptr)),
            };
            if (pinfo.size != .one) {
                @compileError("Fn.borrow expects a single-item pointer `*Env` or `*const Env`");
            }
            const Env = pinfo.child;
            const func = comptime traits.extractFn(body);
            const finfo = @typeInfo(@TypeOf(func)).@"fn";
            const K = traits.captureCount(Env);
            if (finfo.param_types.len != K + info.param_types.len) {
                @compileError("Borrowed closure function arity must equal (captured params + signature params)");
            }

            const Trampoline = struct {
                fn run(raw: ?*anyopaque, args: Args) Ret {
                    const ptr: Ptr = @ptrCast(@alignCast(raw.?));
                    return @call(.auto, func, traits.buildCapturedCallTuple(pinfo.attrs.@"const", finfo, ptr, args));
                }
            };
            return .{
                .ctx = @ptrCast(@constCast(env_ptr)),
                .thunk = Trampoline.run,
            };
        }

        /// Heap-allocates an escaping `Env` closure using `alloc`.
        /// Accepts tuple captures (positional unpacking) or struct/value captures, and either a bare
        /// `fn` or `struct { pub fn _(...) ... }` body type.
        /// Allocator selection in `.ambient` routes scalar envs to `GC_malloc_atomic` and pointer envs to `GC_malloc`.
        pub fn closureWithAlloc(alloc: std.mem.Allocator, env: anytype, comptime body: anytype) std.mem.Allocator.Error!Self {
            const Env = traits.RuntimeEnv(@TypeOf(env));
            const func = comptime traits.extractFn(body);
            const finfo = @typeInfo(@TypeOf(func)).@"fn";
            const K = traits.captureCount(Env);
            if (finfo.param_types.len != K + info.param_types.len) {
                @compileError("Closure function arity must equal (captured params + signature params)");
            }
            const rt_env = traits.toRuntimeEnv(env);

            if (comptime @sizeOf(Env) == 0) {
                const Trampoline = struct {
                    fn run(_: ?*anyopaque, args: Args) Ret {
                        var dummy: Env = undefined;
                        return @call(.auto, func, traits.buildCapturedCallTuple(false, finfo, &dummy, args));
                    }
                };
                return .{ .ctx = null, .thunk = Trampoline.run };
            }

            const ptr = try alloc.create(Env);
            ptr.* = rt_env;

            const Hooks = struct {
                fn run(raw: ?*anyopaque, args: Args) Ret {
                    const env_ptr: *Env = @ptrCast(@alignCast(raw.?));
                    return @call(.auto, func, traits.buildCapturedCallTuple(false, finfo, env_ptr, args));
                }

                fn drop(raw: ?*anyopaque, explicit_alloc: ?std.mem.Allocator) void {
                    const env_ptr: *Env = @ptrCast(@alignCast(raw orelse return));
                    if (comptime config.is_ambient) {
                        const a = explicit_alloc orelse mem.allocFor(Env);
                        a.destroy(env_ptr);
                    } else {
                        if (explicit_alloc) |a| a.destroy(env_ptr);
                    }
                }
            };

            return .{
                .ctx = @ptrCast(ptr),
                .thunk = Hooks.run,
                .drop_fn = if (config.has_gc) {} else Hooks.drop,
            };
        }

        pub const closure = if (config.is_ambient) struct {
            pub fn closure(env: anytype, comptime body: anytype) config.OomResult(Self) {
                const Env = traits.RuntimeEnv(@TypeOf(env));
                return config.unwrapOom(closureWithAlloc(mem.allocFor(Env), env, body));
            }
        }.closure else struct {
            pub fn closure(alloc: std.mem.Allocator, env: anytype, comptime body: anytype) config.OomResult(Self) {
                return config.unwrapOom(closureWithAlloc(alloc, env, body));
            }
        }.closure;

        /// Promotes any callable (`Fn(Sig)`, bare `fn`, `*const fn`, 0-byte combinator,
        /// `Bound`, `Lam`, or compiler-fork closure struct declaring `call`) into `Self`.
        /// Zero-allocation for stateless callables; under `-Dmem=gc`, stateful captures are
        /// routed to `GC_malloc_atomic` (pointer-free) or `GC_malloc` (pointer-bearing).
        pub fn fromWithAlloc(alloc: std.mem.Allocator, callable: anytype) std.mem.Allocator.Error!Self {
            const C = @TypeOf(callable);
            if (comptime C == Self) return callable;
            if (comptime @typeInfo(C) != .@"struct" or @sizeOf(C) == 0) {
                return of(callable);
            }
            if (comptime !traits.isCallableStruct(C)) {
                @compileError("Callable struct `" ++ @typeName(C) ++ "` must declare `pub fn call(...)` or `pub fn _(...)`");
            }

            const ptr = try alloc.create(C);
            ptr.* = callable;

            const Hooks = struct {
                fn run(raw: ?*anyopaque, args: Args) Ret {
                    const obj: *C = @ptrCast(@alignCast(raw.?));
                    return callStructPtr(C, obj, args);
                }

                fn drop(raw: ?*anyopaque, explicit_alloc: ?std.mem.Allocator) void {
                    const obj: *C = @ptrCast(@alignCast(raw orelse return));
                    if (comptime config.is_ambient) {
                        const a = explicit_alloc orelse mem.allocFor(C);
                        a.destroy(obj);
                    } else {
                        if (explicit_alloc) |a| a.destroy(obj);
                    }
                }
            };

            return .{
                .ctx = @ptrCast(ptr),
                .thunk = Hooks.run,
                .drop_fn = if (config.has_gc) {} else Hooks.drop,
            };
        }

        pub const from = if (config.is_ambient) struct {
            pub fn from(callable: anytype) config.OomResult(Self) {
                const C = @TypeOf(callable);
                return config.unwrapOom(fromWithAlloc(mem.allocFor(C), callable));
            }
        }.from else struct {
            pub fn from(alloc: std.mem.Allocator, callable: anytype) config.OomResult(Self) {
                return config.unwrapOom(fromWithAlloc(alloc, callable));
            }
        }.from;
    };
}

/// Type-erases a stateless function, function pointer, `Fn`, or non-generic 0-byte callable into `Fn(...)`
/// with automatic signature inference.
pub fn fnOf(callable: anytype) Fn(traits.InferStatelessSig(@TypeOf(callable))) {
    return Fn(traits.InferStatelessSig(@TypeOf(callable))).of(callable);
}

/// Explicit-signature version of `fnOf` (needed when wrapping generic `fn (anytype)` lambdas).
pub fn fnOfAs(comptime Sig: type, callable: anytype) Fn(Sig) {
    return Fn(Sig).of(callable);
}

/// Zero-allocation stack-borrowed closure `Fn(...)` with automatic signature inference.
pub fn borrowFn(env_ptr: anytype, comptime body: anytype) Fn(traits.InferClosureSig(
    @typeInfo(@TypeOf(env_ptr)).pointer.child,
    @typeInfo(@TypeOf(env_ptr)).pointer.attrs.@"const",
    body,
)) {
    const Ptr = @typeInfo(@TypeOf(env_ptr)).pointer;
    const Sig = traits.InferClosureSig(Ptr.child, Ptr.attrs.@"const", body);
    return Fn(Sig).borrow(env_ptr, body);
}

/// Explicit-signature version of `borrowFn`.
pub fn borrowFnAs(comptime Sig: type, env_ptr: anytype, comptime body: anytype) Fn(Sig) {
    return Fn(Sig).borrow(env_ptr, body);
}

/// Creates a heap-allocated escaping closure `Fn(...)` with automatic signature inference
/// from `env` and `body` (`struct { pub fn _(...) ... }` or a bare `fn`).
/// Under `-Dmem=gc`, scalar envs use `GC_malloc_atomic` and `Fn` is 16 bytes.
pub const closure = if (config.is_ambient) struct {
    pub fn closure(env: anytype, comptime body: anytype) config.OomResult(Fn(traits.InferClosureSig(traits.RuntimeEnv(@TypeOf(env)), false, body))) {
        const Env = traits.RuntimeEnv(@TypeOf(env));
        const Sig = traits.InferClosureSig(Env, false, body);
        return Fn(Sig).closure(env, body);
    }
}.closure else struct {
    pub fn closure(alloc: std.mem.Allocator, env: anytype, comptime body: anytype) config.OomResult(Fn(traits.InferClosureSig(traits.RuntimeEnv(@TypeOf(env)), false, body))) {
        const Env = traits.RuntimeEnv(@TypeOf(env));
        const Sig = traits.InferClosureSig(Env, false, body);
        return Fn(Sig).closure(alloc, env, body);
    }
}.closure;

/// Explicit-signature version of `closure` (useful when non-captured parameters are `anytype`).
pub const closureAs = if (config.is_ambient) struct {
    pub fn closureAs(comptime Sig: type, env: anytype, comptime body: anytype) config.OomResult(Fn(Sig)) {
        return Fn(Sig).closure(env, body);
    }
}.closureAs else struct {
    pub fn closureAs(alloc: std.mem.Allocator, comptime Sig: type, env: anytype, comptime body: anytype) config.OomResult(Fn(Sig)) {
        return Fn(Sig).closure(alloc, env, body);
    }
}.closureAs;

/// Promotes any callable (compiler-fork lambda `fn(x: T) => ...`, block closure, `Bound`, `op`, or
/// bare function) into a first-class GC-managed `Fn(Sig)` with inferred signature.
pub const toFn = if (config.is_ambient) struct {
    pub fn toFn(callable: anytype) config.OomResult(Fn(traits.InferStatelessSig(@TypeOf(callable)))) {
        const Sig = traits.InferStatelessSig(@TypeOf(callable));
        return Fn(Sig).from(callable);
    }
}.toFn else struct {
    pub fn toFn(alloc: std.mem.Allocator, callable: anytype) config.OomResult(Fn(traits.InferStatelessSig(@TypeOf(callable)))) {
        const Sig = traits.InferStatelessSig(@TypeOf(callable));
        return Fn(Sig).from(alloc, callable);
    }
}.toFn;

/// Explicit-signature version of `toFn` (needed for untyped generic lambdas like `fn(x) => x * scale`).
pub const toFnAs = if (config.is_ambient) struct {
    pub fn toFnAs(comptime Sig: type, callable: anytype) config.OomResult(Fn(Sig)) {
        return Fn(Sig).from(callable);
    }
}.toFnAs else struct {
    pub fn toFnAs(alloc: std.mem.Allocator, comptime Sig: type, callable: anytype) config.OomResult(Fn(Sig)) {
        return Fn(Sig).from(alloc, callable);
    }
}.toFnAs;
