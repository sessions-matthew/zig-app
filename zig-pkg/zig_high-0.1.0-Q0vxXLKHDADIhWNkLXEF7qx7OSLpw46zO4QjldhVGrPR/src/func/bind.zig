//! Zero-allocation inline lambdas (`lam`) and value closures (`bind`) for `zig-high`.
//! Supports both `struct { pub fn _(...) ... }` types (without trailing `.f`) and bare functions/methods,
//! positional tuple unpacking (`.{ scale, bias }`), partial application, and `.toFn()` GC promotion.

const std = @import("std");
const config = @import("config");
const traits = @import("traits.zig");
const closure_mod = @import("closure.zig");

/// Zero-byte callable struct wrapping a comptime function or `struct { pub fn _(...) ... }` body.
/// Note: You can also construct `struct { pub fn _(x: anytype) ... }{}` directly with zero wrapper!
pub fn Lam(comptime body: anytype) type {
    const func = comptime traits.extractFn(body);
    const finfo = @typeInfo(@TypeOf(func)).@"fn";
    return struct {
        const Self = @This();
        pub const is_zhigh_lam = true;
        pub const arity = finfo.param_types.len;

        pub inline fn callArgs(_: Self, args: anytype) @TypeOf(@call(.auto, func, args)) {
            return @call(.auto, func, args);
        }

        pub const call = switch (finfo.param_types.len) {
            0 => struct {
                pub inline fn call(_: Self) @TypeOf(func()) {
                    return func();
                }
            }.call,
            1 => struct {
                pub inline fn call(_: Self, a: anytype) @TypeOf(func(a)) {
                    return func(a);
                }
            }.call,
            2 => struct {
                pub inline fn call(_: Self, a: anytype, b: anytype) @TypeOf(func(a, b)) {
                    return func(a, b);
                }
            }.call,
            3 => struct {
                pub inline fn call(_: Self, a: anytype, b: anytype, c: anytype) @TypeOf(func(a, b, c)) {
                    return func(a, b, c);
                }
            }.call,
            4 => struct {
                pub inline fn call(_: Self, a: anytype, b: anytype, c: anytype, d: anytype) @TypeOf(func(a, b, c, d)) {
                    return func(a, b, c, d);
                }
            }.call,
            else => struct {
                pub inline fn call(self: Self, args: anytype) @TypeOf(self.callArgs(args)) {
                    return self.callArgs(args);
                }
            }.call,
        };
    };
}

/// Wraps an inline `struct { pub fn _(...) ... }` type or bare `fn` as a zero-byte callable struct.
pub fn lam(comptime body: anytype) Lam(body) {
    return .{};
}

/// Zero-heap-allocation value closure pairing `env` with `body` (`struct { pub fn _(...) ... }` or `fn`).
/// Supports positional tuple unpacking (`.{ a, b }`), named capture structs (`.{ .min = x }`),
/// bound methods (`zhigh.bind(api_ptr, Api.health)`), partial application, and `.toFn()` GC promotion.
pub fn Bound(comptime Env: type, comptime body: anytype) type {
    const func = comptime traits.extractFn(body);
    const finfo = @typeInfo(@TypeOf(func)).@"fn";
    const K = traits.captureCount(Env);
    if (finfo.param_types.len < K) {
        @compileError("zhigh.bind target function has fewer parameters than captured values");
    }

    return struct {
        const Self = @This();
        pub const is_zhigh_bound = true;
        pub const EnvType = Env;
        pub const bound_fn = func;
        pub const arity = finfo.param_types.len - K;

        env: Env,

        fn UserArgType(comptime user_idx: usize, comptime VT: type) type {
            return finfo.param_types[K + user_idx] orelse traits.RuntimeEnv(VT);
        }

        inline fn coerceUserArg(comptime user_idx: usize, val: anytype) UserArgType(user_idx, @TypeOf(val)) {
            if (comptime finfo.param_types[K + user_idx]) |pt| return @as(pt, val);
            return traits.toRuntimeEnv(val);
        }

        fn CoercedRestTuple(comptime RestTuple: type) type {
            const st = @typeInfo(RestTuple).@"struct";
            comptime var types: [st.field_types.len]type = undefined;
            inline for (st.field_types, 0..) |ft, i| {
                types[i] = UserArgType(i, ft);
            }
            return @Tuple(&types);
        }

        inline fn coerceRestTuple(rest: anytype) CoercedRestTuple(@TypeOf(rest)) {
            const n = @typeInfo(@TypeOf(rest)).@"struct".field_types.len;
            var out: CoercedRestTuple(@TypeOf(rest)) = undefined;
            inline for (0..n) |i| {
                out[i] = coerceUserArg(i, rest[i]);
            }
            return out;
        }

        pub inline fn callArgs(self: *const Self, args: anytype) @TypeOf(@call(
            .auto,
            func,
            traits.buildCapturedCallTuple(true, finfo, &self.env, @as(CoercedRestTuple(@TypeOf(args)), undefined)),
        )) {
            return @call(.auto, func, traits.buildCapturedCallTuple(true, finfo, &self.env, coerceRestTuple(args)));
        }

        pub const call = switch (arity) {
            0 => struct {
                pub inline fn call(self: Self) @TypeOf(@call(
                    .auto,
                    func,
                    traits.buildCapturedCallTuple(true, finfo, @as(*const Env, undefined), .{}),
                )) {
                    return @call(.auto, func, traits.buildCapturedCallTuple(true, finfo, &self.env, .{}));
                }
            }.call,
            1 => struct {
                pub inline fn call(self: Self, a: anytype) @TypeOf(@call(
                    .auto,
                    func,
                    traits.buildCapturedCallTuple(true, finfo, @as(*const Env, undefined), @as(@Tuple(&.{UserArgType(0, @TypeOf(a))}), undefined)),
                )) {
                    return @call(.auto, func, traits.buildCapturedCallTuple(true, finfo, &self.env, .{coerceUserArg(0, a)}));
                }
            }.call,
            2 => struct {
                pub inline fn call(self: Self, a: anytype, b: anytype) @TypeOf(@call(
                    .auto,
                    func,
                    traits.buildCapturedCallTuple(true, finfo, @as(*const Env, undefined), @as(@Tuple(&.{ UserArgType(0, @TypeOf(a)), UserArgType(1, @TypeOf(b)) }), undefined)),
                )) {
                    return @call(.auto, func, traits.buildCapturedCallTuple(true, finfo, &self.env, .{ coerceUserArg(0, a), coerceUserArg(1, b) }));
                }
            }.call,
            3 => struct {
                pub inline fn call(self: Self, a: anytype, b: anytype, c: anytype) @TypeOf(@call(
                    .auto,
                    func,
                    traits.buildCapturedCallTuple(true, finfo, @as(*const Env, undefined), @as(@Tuple(&.{ UserArgType(0, @TypeOf(a)), UserArgType(1, @TypeOf(b)), UserArgType(2, @TypeOf(c)) }), undefined)),
                )) {
                    return @call(.auto, func, traits.buildCapturedCallTuple(true, finfo, &self.env, .{ coerceUserArg(0, a), coerceUserArg(1, b), coerceUserArg(2, c) }));
                }
            }.call,
            4 => struct {
                pub inline fn call(self: Self, a: anytype, b: anytype, c: anytype, d: anytype) @TypeOf(@call(
                    .auto,
                    func,
                    traits.buildCapturedCallTuple(true, finfo, @as(*const Env, undefined), @as(@Tuple(&.{ UserArgType(0, @TypeOf(a)), UserArgType(1, @TypeOf(b)), UserArgType(2, @TypeOf(c)), UserArgType(3, @TypeOf(d)) }), undefined)),
                )) {
                    return @call(.auto, func, traits.buildCapturedCallTuple(true, finfo, &self.env, .{ coerceUserArg(0, a), coerceUserArg(1, b), coerceUserArg(2, c), coerceUserArg(3, d) }));
                }
            }.call,
            else => struct {
                pub inline fn call(self: Self, args: anytype) @TypeOf(self.callArgs(args)) {
                    return self.callArgs(args);
                }
            }.call,
        };

        /// Promotes this value closure onto the GC/heap as an escaping `Fn(...)` (inferred signature).
        pub const toFn = if (config.is_ambient) struct {
            pub fn toFn(self: Self) config.OomResult(closure_mod.Fn(traits.InferClosureSig(Env, false, func))) {
                return closure_mod.closure(self.env, func);
            }
        }.toFn else struct {
            pub fn toFn(self: Self, alloc: std.mem.Allocator) config.OomResult(closure_mod.Fn(traits.InferClosureSig(Env, false, func))) {
                return closure_mod.closure(alloc, self.env, func);
            }
        }.toFn;

        /// Promotes this value closure onto the GC/heap as `Fn(Sig)` with an explicit signature.
        pub const toFnAs = if (config.is_ambient) struct {
            pub fn toFnAs(self: Self, comptime Sig: type) config.OomResult(closure_mod.Fn(Sig)) {
                return closure_mod.closureAs(Sig, self.env, func);
            }
        }.toFnAs else struct {
            pub fn toFnAs(self: Self, alloc: std.mem.Allocator, comptime Sig: type) config.OomResult(closure_mod.Fn(Sig)) {
                return closure_mod.closureAs(alloc, Sig, self.env, func);
            }
        }.toFnAs;
    };
}

/// Captures `env` (tuple `.{ a, b }`, struct literal `.{ .min = x }`, scalar, or pointer `&obj`)
/// into a zero-heap-allocation value closure `Bound`.
pub fn bind(env: anytype, comptime body: anytype) Bound(traits.RuntimeEnv(@TypeOf(env)), body) {
    return .{ .env = traits.toRuntimeEnv(env) };
}
