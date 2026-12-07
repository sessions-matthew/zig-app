//! Comptime callable, closure extraction, tuple-unpacking & signature-inference traits for `zig-high`.
//! Supports bare functions, function pointers, stateless combinators (`op`),
//! inline `struct { pub fn _(...) ... }{}` literals, value closures (`Bound`), and 16B GC closures (`Fn`).

const std = @import("std");

/// Normalizes comptime-only literal types inside an environment value
/// (`comptime_int` -> `i64`, `comptime_float` -> `f64`, `.enum_literal` -> `[]const u8`,
/// string literal `*const [N:0]u8` -> `[]const u8`, `.null` -> `?void`) recursively
/// through tuples and anonymous structs via Zig 0.17 `@Tuple` / `@Struct`.
pub fn RuntimeEnv(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .comptime_int => i64,
        .comptime_float => f64,
        .enum_literal => []const u8,
        .null => ?void,
        .pointer => |p| blk: {
            if (p.size == .one and p.attrs.@"const") {
                switch (@typeInfo(p.child)) {
                    .array => |arr| {
                        if (arr.child == u8) break :blk []const u8;
                    },
                    else => {},
                }
            }
            break :blk T;
        },
        .@"struct" => |st| blk: {
            var changed = false;
            comptime var field_types: [st.field_types.len]type = undefined;
            inline for (st.field_types, st.field_attrs, 0..) |ft, fa, i| {
                if (fa.@"comptime") changed = true;
                const rft = RuntimeEnv(ft);
                if (rft != ft) changed = true;
                field_types[i] = rft;
            }
            if (!changed) break :blk T;
            if (st.is_tuple) break :blk @Tuple(&field_types);
            break :blk @Struct(.auto, null, st.field_names, &field_types, &@splat(.{}));
        },
        else => T,
    };
}

/// Converts a literal/runtime capture value into its concrete `RuntimeEnv(@TypeOf(val))`.
pub fn toRuntimeEnv(val: anytype) RuntimeEnv(@TypeOf(val)) {
    const T = @TypeOf(val);
    const Out = RuntimeEnv(T);
    if (comptime T == Out) return val;

    return switch (@typeInfo(T)) {
        .comptime_int => @as(i64, val),
        .comptime_float => @as(f64, val),
        .enum_literal => @tagName(val),
        .null => @as(?void, null),
        .pointer => @as([]const u8, val),
        .@"struct" => |st| blk: {
            var out: Out = undefined;
            inline for (st.field_names, 0..) |fname, i| {
                if (comptime st.is_tuple) {
                    out[i] = toRuntimeEnv(val[i]);
                } else {
                    @field(out, fname) = toRuntimeEnv(@field(val, fname));
                }
            }
            break :blk out;
        },
        else => val,
    };
}

fn CallableWrapper(comptime B: type, comptime inst: B) type {
    if (@hasDecl(B, "call")) {
        const cinfo = @typeInfo(@TypeOf(B.call)).@"fn";
        if (cinfo.param_types.len == 0) {
            @compileError("Callable struct `call` must accept self as its first parameter");
        }
        const p0 = cinfo.param_types[0];
        const self_is_ptr = p0 != null and @typeInfo(p0.?) == .pointer;
        const self_arg = if (self_is_ptr) &inst else inst;
        const arity = cinfo.param_types.len - 1;
        return switch (arity) {
            0 => struct {
                pub fn _() @TypeOf(@call(.auto, B.call, .{self_arg})) {
                    return @call(.auto, B.call, .{self_arg});
                }
            },
            1 => if (cinfo.param_types[1]) |P0| struct {
                pub fn _(a: P0) @TypeOf(@call(.auto, B.call, .{ self_arg, a })) {
                    return @call(.auto, B.call, .{ self_arg, a });
                }
            } else struct {
                pub fn _(a: anytype) @TypeOf(@call(.auto, B.call, .{ self_arg, a })) {
                    return @call(.auto, B.call, .{ self_arg, a });
                }
            },
            2 => blk: {
                const M0 = cinfo.param_types[1];
                const M1 = cinfo.param_types[2];
                if (M0 != null and M1 != null) {
                    break :blk struct {
                        pub fn _(a: M0.?, b: M1.?) @TypeOf(@call(.auto, B.call, .{ self_arg, a, b })) {
                            return @call(.auto, B.call, .{ self_arg, a, b });
                        }
                    };
                } else if (M0 != null and M1 == null) {
                    break :blk struct {
                        pub fn _(a: M0.?, b: anytype) @TypeOf(@call(.auto, B.call, .{ self_arg, a, b })) {
                            return @call(.auto, B.call, .{ self_arg, a, b });
                        }
                    };
                } else if (M0 == null and M1 != null) {
                    break :blk struct {
                        pub fn _(a: anytype, b: M1.?) @TypeOf(@call(.auto, B.call, .{ self_arg, a, b })) {
                            return @call(.auto, B.call, .{ self_arg, a, b });
                        }
                    };
                } else {
                    break :blk struct {
                        pub fn _(a: anytype, b: anytype) @TypeOf(@call(.auto, B.call, .{ self_arg, a, b })) {
                            return @call(.auto, B.call, .{ self_arg, a, b });
                        }
                    };
                }
            },
            3 => if (!cinfo.is_generic and cinfo.param_types[1] != null and cinfo.param_types[2] != null and cinfo.param_types[3] != null) struct {
                pub fn _(
                    a: cinfo.param_types[1].?,
                    b: cinfo.param_types[2].?,
                    c: cinfo.param_types[3].?,
                ) @TypeOf(@call(.auto, B.call, .{ self_arg, a, b, c })) {
                    return @call(.auto, B.call, .{ self_arg, a, b, c });
                }
            } else if (cinfo.param_types[1]) |P0| struct {
                pub fn _(a: P0, b: anytype, c: anytype) @TypeOf(@call(.auto, B.call, .{ self_arg, a, b, c })) {
                    return @call(.auto, B.call, .{ self_arg, a, b, c });
                }
            } else struct {
                pub fn _(a: anytype, b: anytype, c: anytype) @TypeOf(@call(.auto, B.call, .{ self_arg, a, b, c })) {
                    return @call(.auto, B.call, .{ self_arg, a, b, c });
                }
            },
            4 => if (!cinfo.is_generic and cinfo.param_types[1] != null and cinfo.param_types[2] != null and cinfo.param_types[3] != null and cinfo.param_types[4] != null) struct {
                pub fn _(
                    a: cinfo.param_types[1].?,
                    b: cinfo.param_types[2].?,
                    c: cinfo.param_types[3].?,
                    d: cinfo.param_types[4].?,
                ) @TypeOf(@call(.auto, B.call, .{ self_arg, a, b, c, d })) {
                    return @call(.auto, B.call, .{ self_arg, a, b, c, d });
                }
            } else if (cinfo.param_types[1]) |P0| struct {
                pub fn _(a: P0, b: anytype, c: anytype, d: anytype) @TypeOf(@call(.auto, B.call, .{ self_arg, a, b, c, d })) {
                    return @call(.auto, B.call, .{ self_arg, a, b, c, d });
                }
            } else struct {
                pub fn _(a: anytype, b: anytype, c: anytype, d: anytype) @TypeOf(@call(.auto, B.call, .{ self_arg, a, b, c, d })) {
                    return @call(.auto, B.call, .{ self_arg, a, b, c, d });
                }
            },
            else => @compileError("Callable struct wrapper supports up to 4 parameters"),
        };
    }
    return B;
}

fn CallableStructTypeFnType(comptime B: type) type {
    if (@hasDecl(B, "_")) {
        return @TypeOf(@field(B, "_"));
    }
    if (@hasDecl(B, "call")) {
        const cinfo = @typeInfo(@TypeOf(B.call)).@"fn";
        const arity = cinfo.param_types.len - 1;
        const dummy_self = @as(B, undefined);
        const self_is_ptr = cinfo.param_types.len > 0 and cinfo.param_types[0] != null and @typeInfo(cinfo.param_types[0].?) == .pointer;
        const self_arg = if (self_is_ptr) &dummy_self else dummy_self;
        return switch (arity) {
            0 => fn () @TypeOf(@call(.auto, B.call, .{self_arg})),
            1 => if (cinfo.param_types[1]) |P0|
                fn (P0) @TypeOf(@call(.auto, B.call, .{ self_arg, @as(P0, undefined) }))
            else
                @TypeOf(struct {
                    pub fn _(_: anytype) void {}
                }._),
            else => @compileError("Use comptime lambda value or concrete types for CallableWrapper"),
        };
    }
    const st = @typeInfo(B).@"struct";
    var found: ?[:0]const u8 = null;
    for (st.decl_names) |dname| {
        if (@typeInfo(@TypeOf(@field(B, dname))) == .@"fn") {
            if (found != null) {
                @compileError("Closure struct has multiple public functions; name the entry point `pub fn _`");
            }
            found = dname;
        }
    }
    if (found) |name| return @TypeOf(@field(B, name));
    @compileError("Closure struct function must be marked `pub` (e.g. `pub fn _(...)`)");
}

/// Extracts the function value from a bare function (`fn`, `*const fn`), a comptime callable
/// lambda/struct instance (`fn(...) => ...`, `fn(...) { ... }`), or a container type (`struct { pub fn _(...) ... }`).
pub fn ExtractedFnType(comptime body: anytype) type {
    const B = @TypeOf(body);
    if (B == type) {
        if (@typeInfo(body) != .@"struct") {
            @compileError("Closure body type must be a struct containing `pub fn _(...)` or a single `pub fn`");
        }
        if (@hasDecl(body, "_")) {
            return @TypeOf(@field(body, "_"));
        }
        const st = @typeInfo(body).@"struct";
        comptime var found: ?[:0]const u8 = null;
        inline for (st.decl_names) |dname| {
            if (@typeInfo(@TypeOf(@field(body, dname))) == .@"fn") {
                if (found != null) {
                    @compileError("Closure struct has multiple public functions; name the entry point `pub fn _`");
                }
                found = dname;
            }
        }
        if (found) |name| return @TypeOf(@field(body, name));
        @compileError("Closure struct function must be marked `pub` (e.g. `pub fn _(...)`)");
    }
    return switch (@typeInfo(B)) {
        .@"fn", .pointer => B,
        .@"struct" => if (@hasDecl(B, "call"))
            @TypeOf(CallableWrapper(B, body)._)
        else
            CallableStructTypeFnType(B),
        else => @compileError("Expected a function, lambda, or `struct { pub fn _(...) ... }`, found " ++ @typeName(B)),
    };
}

/// Returns the extracted function / function pointer from `body`.
pub inline fn extractFn(comptime body: anytype) ExtractedFnType(body) {
    const B = @TypeOf(body);
    if (comptime B == type) {
        if (comptime @hasDecl(body, "_")) {
            return @field(body, "_");
        }
        const st = @typeInfo(body).@"struct";
        inline for (st.decl_names) |dname| {
            if (comptime @typeInfo(@TypeOf(@field(body, dname))) == .@"fn") {
                return @field(body, dname);
            }
        }
        unreachable;
    }
    if (comptime @typeInfo(B) == .@"struct") {
        if (comptime @hasDecl(B, "call")) {
            return CallableWrapper(B, body)._;
        }
        return extractFn(B);
    }
    return body;
}

pub inline fn isTupleEnv(comptime Env: type) bool {
    return @typeInfo(Env) == .@"struct" and @typeInfo(Env).@"struct".is_tuple;
}

pub inline fn captureCount(comptime Env: type) usize {
    return if (isTupleEnv(Env)) @typeInfo(Env).@"struct".field_types.len else 1;
}

fn CaptureArgType(comptime EnvPtr: type, comptime env_is_const: bool, comptime finfo: std.builtin.Type.Fn, comptime k: usize) type {
    const Env = @typeInfo(EnvPtr).pointer.child;
    if (isTupleEnv(Env)) {
        const st = @typeInfo(Env).@"struct";
        const SlotT = st.field_types[k];
        const pt = finfo.param_types[k];
        if (pt != null and @typeInfo(pt.?) == .pointer and pt.? != SlotT) {
            return if (env_is_const) *const SlotT else *SlotT;
        }
        return SlotT;
    } else {
        const pt = finfo.param_types[0];
        if (@typeInfo(Env) == .pointer) {
            const Inner = @typeInfo(Env).pointer.child;
            if (pt) |p_t| {
                if (@typeInfo(p_t) == .pointer and @typeInfo(p_t).pointer.child == Env) {
                    return EnvPtr;
                }
                if (p_t == Inner) return Inner;
            }
            return Env;
        }
        if (pt) |p_t| {
            if (@typeInfo(p_t) == .pointer) return EnvPtr;
            return Env;
        }
        return if (@typeInfo(Env) == .@"struct") EnvPtr else Env;
    }
}

fn captureArgValue(
    comptime EnvPtr: type,
    comptime env_is_const: bool,
    comptime finfo: std.builtin.Type.Fn,
    comptime k: usize,
    env_ptr: EnvPtr,
) CaptureArgType(EnvPtr, env_is_const, finfo, k) {
    const Env = @typeInfo(EnvPtr).pointer.child;
    if (comptime isTupleEnv(Env)) {
        const st = @typeInfo(Env).@"struct";
        const SlotT = st.field_types[k];
        const pt = finfo.param_types[k];
        if (comptime pt != null and @typeInfo(pt.?) == .pointer and pt.? != SlotT) {
            return &env_ptr[k];
        }
        return env_ptr[k];
    } else {
        const pt = finfo.param_types[0];
        if (comptime @typeInfo(Env) == .pointer) {
            const Inner = @typeInfo(Env).pointer.child;
            if (comptime pt) |p_t| {
                if (@typeInfo(p_t) == .pointer and @typeInfo(p_t).pointer.child == Env) {
                    return env_ptr;
                }
                if (p_t == Inner) return env_ptr.*.*;
            }
            return env_ptr.*;
        }
        if (comptime pt) |p_t| {
            if (@typeInfo(p_t) == .pointer) return env_ptr;
            return env_ptr.*;
        }
        return if (comptime @typeInfo(Env) == .@"struct") env_ptr else env_ptr.*;
    }
}

/// Tuple type combining `K` unpacked/resolved captures from `EnvPtr` with `RestTuple` user arguments.
pub fn CapturedCallTupleType(
    comptime EnvPtr: type,
    comptime env_is_const: bool,
    comptime finfo: std.builtin.Type.Fn,
    comptime RestTuple: type,
) type {
    const Env = @typeInfo(EnvPtr).pointer.child;
    const K = captureCount(Env);
    const rest_fields = @typeInfo(RestTuple).@"struct".field_types;
    comptime var types: [K + rest_fields.len]type = undefined;
    inline for (0..K) |k| {
        types[k] = CaptureArgType(EnvPtr, env_is_const, finfo, k);
    }
    inline for (rest_fields, 0..) |rt, i| {
        types[K + i] = rt;
    }
    return @Tuple(&types);
}

/// Builds a runtime call argument tuple unpacking captures from `env_ptr` followed by `rest`.
pub inline fn buildCapturedCallTuple(
    comptime env_is_const: bool,
    comptime finfo: std.builtin.Type.Fn,
    env_ptr: anytype,
    rest: anytype,
) CapturedCallTupleType(@TypeOf(env_ptr), env_is_const, finfo, @TypeOf(rest)) {
    const EnvPtr = @TypeOf(env_ptr);
    const Env = @typeInfo(EnvPtr).pointer.child;
    const K = comptime captureCount(Env);
    const rest_len = @typeInfo(@TypeOf(rest)).@"struct".field_types.len;
    var out: CapturedCallTupleType(EnvPtr, env_is_const, finfo, @TypeOf(rest)) = undefined;
    inline for (0..K) |k| {
        out[k] = captureArgValue(EnvPtr, env_is_const, finfo, k, env_ptr);
    }
    inline for (0..rest_len) |i| {
        out[K + i] = rest[i];
    }
    return out;
}

pub fn MakeFnSig(comptime params: []const ?type, comptime Ret: type) type {
    return switch (params.len) {
        0 => fn () Ret,
        1 => fn (params[0].?) Ret,
        2 => fn (params[0].?, params[1].?) Ret,
        3 => fn (params[0].?, params[1].?, params[2].?) Ret,
        4 => fn (params[0].?, params[1].?, params[2].?, params[3].?) Ret,
        5 => fn (params[0].?, params[1].?, params[2].?, params[3].?, params[4].?) Ret,
        6 => fn (params[0].?, params[1].?, params[2].?, params[3].?, params[4].?, params[5].?) Ret,
        else => @compileError("Closure signature inference supports up to 6 trailing parameters; use closureAs / borrowFnAs"),
    };
}

/// Infers `Fn(Sig)` signature type by stripping `K` captured parameters from `body`.
pub fn InferClosureSig(comptime Env: type, comptime env_is_const: bool, comptime body: anytype) type {
    const func = comptime extractFn(body);
    const finfo = @typeInfo(@TypeOf(func)).@"fn";
    const K = captureCount(Env);
    if (finfo.param_types.len < K) {
        @compileError("Closure body has fewer parameters than captured values");
    }
    const tail = finfo.param_types[K..];
    inline for (tail) |pt| {
        if (pt == null) {
            @compileError("zhigh.closure requires concrete parameter types for non-captured arguments (use closureAs for explicit Fn signature)");
        }
    }
    const EnvPtr = if (env_is_const) *const Env else *Env;
    const TailTuple = blk: {
        comptime var ttypes: [tail.len]type = undefined;
        inline for (tail, 0..) |pt, i| ttypes[i] = pt.?;
        break :blk @Tuple(&ttypes);
    };
    const DummyFull = CapturedCallTupleType(EnvPtr, env_is_const, finfo, TailTuple);
    const Ret = finfo.return_type orelse @TypeOf(@call(.auto, func, @as(DummyFull, undefined)));
    return MakeFnSig(tail, Ret);
}

/// Infers concrete `fn (...) Ret` signature for a zero-capture callable passed to `fnOf`.
pub fn InferStatelessSig(comptime Callable: type) type {
    switch (@typeInfo(Callable)) {
        .@"fn" => return Callable,
        .pointer => |p| switch (@typeInfo(p.child)) {
            .@"fn" => return p.child,
            else => @compileError("fnOf expects a function or 0-byte callable struct"),
        },
        .@"struct" => {
            if (@hasDecl(Callable, "is_zhigh_fn")) return Callable.Signature;
            const dname = resolveStructCallableDecl(Callable) orelse @compileError("fnOf requires a callable struct");
            const finfo = @typeInfo(@TypeOf(@field(Callable, dname))).@"fn";
            const has_self = std.mem.eql(u8, dname, "call") or
                (@typeInfo(Callable).@"struct".field_types.len > 0);
            const start: usize = if (has_self) 1 else 0;
            const tail = finfo.param_types[start..];
            inline for (tail) |pt| {
                if (pt == null) {
                    @compileError("zhigh.fnOf cannot infer signature from generic `anytype` callable; use `zhigh.fnOfAs(fn (T) R, ...)`");
                }
            }
            const Ret = finfo.return_type orelse ret_blk: {
                const target_fn = @field(Callable, dname);
                comptime var ttypes: [tail.len]type = undefined;
                inline for (tail, 0..) |pt, i| ttypes[i] = pt.?;
                const DummyTail = @Tuple(&ttypes);
                const dummy_tail = makeDummyArgsTuple(DummyTail);
                if (has_self) {
                    const p0 = finfo.param_types[0].?;
                    break :ret_blk @TypeOf(@call(.auto, target_fn, prependArg(@as(p0, undefined), dummy_tail)));
                }
                break :ret_blk @TypeOf(@call(.auto, target_fn, dummy_tail));
            };
            return MakeFnSig(tail, Ret);
        },
        else => @compileError("Unsupported type for fnOf: " ++ @typeName(Callable)),
    }
}

/// Prepends `First` to a tuple type `RestTuple` at comptime (since `++` only accepts comptime values).
pub fn PrependTuple(comptime First: type, comptime RestTuple: type) type {
    const st = @typeInfo(RestTuple).@"struct";
    comptime var types: [1 + st.field_types.len]type = undefined;
    types[0] = First;
    inline for (st.field_types, 0..) |ft, i| {
        types[1 + i] = ft;
    }
    return @Tuple(&types);
}

/// Constructs a runtime tuple consisting of `first` followed by all elements of `rest`.
pub inline fn prependArg(first: anytype, rest: anytype) PrependTuple(@TypeOf(first), @TypeOf(rest)) {
    var out: PrependTuple(@TypeOf(first), @TypeOf(rest)) = undefined;
    out[0] = first;
    const rest_len = @typeInfo(@TypeOf(rest)).@"struct".field_types.len;
    inline for (0..rest_len) |i| {
        out[1 + i] = rest[i];
    }
    return out;
}

pub fn StoredFn(comptime FnType: type) type {
    return switch (@typeInfo(FnType)) {
        .@"fn" => *const FnType,
        else => FnType,
    };
}

pub inline fn toStored(f: anytype) StoredFn(@TypeOf(f)) {
    return switch (@typeInfo(@TypeOf(f))) {
        .@"fn" => &f,
        else => f,
    };
}

fn resolveStructCallableDecl(comptime S: type) ?[:0]const u8 {
    if (@hasDecl(S, "call")) return "call";
    if (@hasDecl(S, "_")) {
        if (@typeInfo(@TypeOf(@field(S, "_"))) == .@"fn") return "_";
    }
    const st = @typeInfo(S).@"struct";
    var found: ?[:0]const u8 = null;
    for (st.decl_names) |dname| {
        if (@typeInfo(@TypeOf(@field(S, dname))) == .@"fn") {
            if (found != null) return null;
            found = dname;
        }
    }
    return found;
}

pub fn isCallableStruct(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and resolveStructCallableDecl(T) != null;
}

inline fn invokeStructArgs(comptime S: type, obj_ptr: *const S, args: anytype) InvokeStructReturnType(S, @TypeOf(args)) {
    const dname = comptime resolveStructCallableDecl(S) orelse @compileError(@typeName(S) ++ " must declare `pub fn call(...)` or `pub fn _(...)`");
    if (comptime std.mem.eql(u8, dname, "call")) {
        const finfo = @typeInfo(@TypeOf(S.call)).@"fn";
        const p0 = if (finfo.param_types.len > 0) finfo.param_types[0] else null;
        if (comptime p0 != null and @typeInfo(p0.?) == .pointer) {
            return @call(.auto, S.call, prependArg(obj_ptr, args));
        }
        return @call(.auto, S.call, prependArg(obj_ptr.*, args));
    }
    const st = @typeInfo(S).@"struct";
    const func = @field(S, dname);
    const finfo = @typeInfo(@TypeOf(func)).@"fn";
    const arity = @typeInfo(@TypeOf(args)).@"struct".field_types.len;
    if (comptime st.field_types.len == 0 and finfo.param_types.len == arity) {
        return @call(.auto, func, args);
    }
    if (comptime finfo.param_types.len == 1 + arity) {
        const p0 = finfo.param_types[0];
        if (comptime p0 != null and @typeInfo(p0.?) == .pointer) {
            return @call(.auto, func, prependArg(obj_ptr, args));
        }
        return @call(.auto, func, prependArg(obj_ptr.*, args));
    }
    @compileError("Callable struct `" ++ @typeName(S) ++ "` method `" ++ dname ++ "` has unexpected arity");
}

fn makeDummyArgsTuple(comptime TupleT: type) TupleT {
    const st = @typeInfo(TupleT).@"struct";
    var out: TupleT = undefined;
    inline for (st.field_types, 0..) |ft, i| {
        if (ft == comptime_int) {
            out[i] = 0;
        } else if (ft == comptime_float) {
            out[i] = 0.0;
        }
    }
    return out;
}

fn InvokeStructReturnType(comptime S: type, comptime ArgsTuple: type) type {
    const dname = comptime resolveStructCallableDecl(S) orelse @compileError(@typeName(S) ++ " must declare `pub fn call(...)` or `pub fn _(...)`");
    if (comptime std.mem.eql(u8, dname, "call")) {
        const finfo = @typeInfo(@TypeOf(S.call)).@"fn";
        if (finfo.return_type) |rt| return rt;
        const p0 = if (finfo.param_types.len > 0) finfo.param_types[0] else null;
        const SelfArg = if (p0 != null and @typeInfo(p0.?) == .pointer) *const S else S;
        const CallArgs = PrependTuple(SelfArg, ArgsTuple);
        return @TypeOf(@call(.auto, S.call, makeDummyArgsTuple(CallArgs)));
    }
    const st = @typeInfo(S).@"struct";
    const func = @field(S, dname);
    const finfo = @typeInfo(@TypeOf(func)).@"fn";
    const arity = @typeInfo(ArgsTuple).@"struct".field_types.len;
    if (st.field_types.len == 0 and finfo.param_types.len == arity) {
        if (finfo.return_type) |rt| return rt;
        return @TypeOf(@call(.auto, func, makeDummyArgsTuple(ArgsTuple)));
    }
    if (finfo.param_types.len == 1 + arity) {
        if (finfo.return_type) |rt| return rt;
        const p0 = finfo.param_types[0];
        const SelfArg = if (p0 != null and @typeInfo(p0.?) == .pointer) *const S else S;
        const CallArgs = PrependTuple(SelfArg, ArgsTuple);
        return @TypeOf(@call(.auto, func, makeDummyArgsTuple(CallArgs)));
    }
    @compileError("Callable struct `" ++ @typeName(S) ++ "` method `" ++ dname ++ "` has unexpected arity");
}

/// Infers a concrete accumulator type for `fold(initial, reducer)` when `initial`
/// is an untyped literal (`0` or `0.0`).
pub fn FoldAccType(comptime Item: type, comptime Initial: type, comptime Reducer: type) type {
    return switch (Initial) {
        comptime_int => blk: {
            const R = ReturnType2(Reducer, comptime_int, Item);
            break :blk if (R == comptime_int) i64 else R;
        },
        comptime_float => blk: {
            const R = ReturnType2(Reducer, comptime_float, Item);
            break :blk if (R == comptime_float) f64 else R;
        },
        else => Initial,
    };
}

pub inline fn call0(callable: anytype) ReturnType0(@TypeOf(callable)) {
    const C = @TypeOf(callable);
    return switch (@typeInfo(C)) {
        .@"fn", .pointer => callable(),
        .@"struct" => invokeStructArgs(C, &callable, .{}),
        else => @compileError("Expected 0-arg function, function pointer, or callable struct, found " ++ @typeName(C)),
    };
}

pub inline fn call1(callable: anytype, item: anytype) ReturnType1(@TypeOf(callable), @TypeOf(item)) {
    const C = @TypeOf(callable);
    return switch (@typeInfo(C)) {
        .@"fn", .pointer => callable(item),
        .@"struct" => invokeStructArgs(C, &callable, .{item}),
        else => @compileError("Expected 1-arg function, function pointer, or callable struct, found " ++ @typeName(C)),
    };
}

pub inline fn call2(callable: anytype, a: anytype, b: anytype) ReturnType2(@TypeOf(callable), @TypeOf(a), @TypeOf(b)) {
    const C = @TypeOf(callable);
    return switch (@typeInfo(C)) {
        .@"fn", .pointer => callable(a, b),
        .@"struct" => invokeStructArgs(C, &callable, .{ a, b }),
        else => @compileError("Expected 2-arg function or callable struct, found " ++ @typeName(C)),
    };
}

pub fn ReturnType0(comptime Callable: type) type {
    return switch (@typeInfo(Callable)) {
        .@"fn" => |f| f.return_type orelse @TypeOf(@as(*const Callable, undefined)()),
        .pointer => |p| switch (@typeInfo(p.child)) {
            .@"fn" => |f| f.return_type orelse @TypeOf(@as(Callable, undefined)()),
            else => @compileError("Expected pointer to function"),
        },
        .@"struct" => InvokeStructReturnType(Callable, @Tuple(&.{})),
        else => @compileError("Unsupported 0-arg callable type: " ++ @typeName(Callable)),
    };
}

pub fn ReturnType1(comptime Callable: type, comptime Item: type) type {
    return switch (@typeInfo(Callable)) {
        .@"fn" => |f| f.return_type orelse @TypeOf(@as(*const Callable, undefined)(@as(Item, undefined))),
        .pointer => |p| switch (@typeInfo(p.child)) {
            .@"fn" => |f| f.return_type orelse @TypeOf(@as(Callable, undefined)(@as(Item, undefined))),
            else => @compileError("Expected pointer to function"),
        },
        .@"struct" => InvokeStructReturnType(Callable, @Tuple(&.{Item})),
        else => @compileError("Unsupported callable type: " ++ @typeName(Callable)),
    };
}

pub fn ReturnType2(comptime Callable: type, comptime A: type, comptime B: type) type {
    return switch (@typeInfo(Callable)) {
        .@"fn" => |f| f.return_type orelse @TypeOf(@as(*const Callable, undefined)(@as(A, undefined), @as(B, undefined))),
        .pointer => |p| switch (@typeInfo(p.child)) {
            .@"fn" => |f| f.return_type orelse @TypeOf(@as(Callable, undefined)(@as(A, undefined), @as(B, undefined))),
            else => @compileError("Expected pointer to function"),
        },
        .@"struct" => InvokeStructReturnType(Callable, @Tuple(&.{ A, B })),
        else => @compileError("Unsupported 2-arg callable type: " ++ @typeName(Callable)),
    };
}
