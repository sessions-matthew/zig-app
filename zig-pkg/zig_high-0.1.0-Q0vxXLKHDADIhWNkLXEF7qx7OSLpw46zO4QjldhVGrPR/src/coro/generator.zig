//! Zero-allocation stackless coroutines and lazy generators for Zig 0.17.
//! Supports symmetric/generator iteration (`.next()`, `.seq()`), asymmetric input resumption
//! (`.resumeWith(input)`), stage-persisted `StepCtx`, and fallible error-union coroutines.

const std = @import("std");
const config = @import("config");
const collections = if (config.enable_collections) @import("collections") else struct {};

pub const CoroStatus = enum(u8) {
    initial,
    running,
    suspended,
    completed,
};

/// Result yielded or returned by a stackless coroutine step.
pub fn Poll(comptime Yield: type, comptime Return: type) type {
    return union(enum) {
        pub const is_coro_poll = true;
        pub const YieldType = Yield;
        pub const ReturnType = Return;

        yielded: Yield,
        done: Return,
    };
}

/// Lightweight execution cursor passed to `Machine.step(*State, *StepCtx(Y, R), ...)` so
/// state machines can advance `stage` in a single expression via `cx.yieldAt(...)`.
pub fn StepCtx(comptime Yield: type, comptime Return: type) type {
    return struct {
        pub const is_step_ctx = true;
        pub const PollType = Poll(Yield, Return);

        stage: u32,

        pub inline fn yieldAt(self: *@This(), next_stage: u32, value: Yield) PollType {
            self.stage = next_stage;
            return .{ .yielded = value };
        }

        pub inline fn finish(self: *@This(), value: Return) PollType {
            _ = self;
            return .{ .done = value };
        }

        pub inline fn done(self: *@This()) PollType {
            if (Return != void) @compileError("StepCtx.done() requires Return == void; use finish(value)");
            _ = self;
            return .{ .done = {} };
        }
    };
}

fn isStepCtxPtr(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| p.size == .one and !p.attrs.@"const" and @typeInfo(p.child) == .@"struct" and @hasDecl(p.child, "is_step_ctx"),
        else => false,
    };
}

fn validateStepFn(comptime Machine: type) type {
    if (!@hasDecl(Machine, "step")) {
        @compileError(@typeName(Machine) ++ " must declare `pub fn step(self: *Self, ...)` returning Poll(Yield, Return)");
    }
    const FnType = @TypeOf(Machine.step);
    const ti = @typeInfo(FnType);
    if (ti != .@"fn") @compileError(@typeName(Machine) ++ ".step must be a function");
    const fn_info = ti.@"fn";
    if (fn_info.param_types.len == 0) @compileError(@typeName(Machine) ++ ".step must accept `self: *" ++ @typeName(Machine) ++ "`");
    const self_param = fn_info.param_types[0] orelse @compileError("step self parameter cannot be generic");
    if (self_param != *Machine) {
        @compileError(@typeName(Machine) ++ ".step first parameter must be *" ++ @typeName(Machine));
    }
    return FnType;
}

/// Stackless coroutine wrapper driven by a user `Machine` struct defining `pub fn step(...)`.
/// Stores all machine state inline (no heap allocation, no secondary call stack).
pub fn Coro(comptime Machine: type) type {
    const FnType = validateStepFn(Machine);
    const fn_info = @typeInfo(FnType).@"fn";
    const RetType = fn_info.return_type orelse @compileError("Coroutine step function must have a concrete return type");

    const is_fallible = (@typeInfo(RetType) == .error_union);
    const ErrSet = if (is_fallible) @typeInfo(RetType).error_union.error_set else error{};
    const RawPoll = if (is_fallible) @typeInfo(RetType).error_union.payload else RetType;

    if (@typeInfo(RawPoll) != .@"union" or !@hasDecl(RawPoll, "is_coro_poll")) {
        @compileError(@typeName(Machine) ++ ".step must return coro.Poll(Yield, Return) or ErrorSet!coro.Poll(Yield, Return)");
    }

    const Yield = RawPoll.YieldType;
    const Return = RawPoll.ReturnType;

    const has_ctx = fn_info.param_types.len >= 2 and isStepCtxPtr(fn_info.param_types[1] orelse @compileError("Generic ctx parameter unsupported"));
    const input_idx: usize = if (has_ctx) 2 else 1;
    if (fn_info.param_types.len > input_idx + 1) {
        @compileError(@typeName(Machine) ++ ".step accepts at most (self, *StepCtx, input)");
    }
    const has_input = (fn_info.param_types.len == input_idx + 1);
    const Input = if (has_input)
        (fn_info.param_types[input_idx] orelse @compileError("Coroutine input parameter cannot be generic"))
    else
        void;

    const ResumeResult = if (is_fallible) ErrSet!RawPoll else RawPoll;

    return struct {
        const Self = @This();
        pub const StateType = Machine;
        pub const YieldType = Yield;
        pub const ReturnType = Return;
        pub const InputType = Input;
        pub const PollType = RawPoll;
        pub const is_sequence_compatible = (!has_input and !is_fallible);
        pub const Item = if (is_sequence_compatible) Yield else void;

        machine: Machine,
        stage: u32 = 0,
        coro_status: CoroStatus = .initial,
        result_value: ?Return = null,

        pub fn init(machine: Machine) Self {
            return .{ .machine = machine };
        }

        pub fn status(self: *const Self) CoroStatus {
            return self.coro_status;
        }

        pub fn isDone(self: *const Self) bool {
            return self.coro_status == .completed;
        }

        pub fn returnValue(self: *const Self) ?Return {
            return self.result_value;
        }

        pub fn reset(self: *Self, machine: Machine) void {
            self.* = .{ .machine = machine };
        }

        pub fn resumeWith(self: *Self, input: Input) ResumeResult {
            std.debug.assert(self.coro_status != .running);
            if (self.coro_status == .completed) {
                return .{ .done = self.result_value.? };
            }

            self.coro_status = .running;
            var cx: StepCtx(Yield, Return) = .{ .stage = self.stage };

            const raw_out: ResumeResult = blk: {
                if (comptime has_ctx and has_input) {
                    break :blk self.machine.step(&cx, input);
                } else if (comptime has_ctx) {
                    break :blk self.machine.step(&cx);
                } else if (comptime has_input) {
                    break :blk self.machine.step(input);
                } else {
                    break :blk self.machine.step();
                }
            };

            self.stage = cx.stage;

            if (comptime is_fallible) {
                const poll_val = raw_out catch |err| {
                    self.coro_status = .completed;
                    return err;
                };
                switch (poll_val) {
                    .yielded => self.coro_status = .suspended,
                    .done => |ret| {
                        self.coro_status = .completed;
                        self.result_value = ret;
                    },
                }
                return poll_val;
            } else {
                switch (raw_out) {
                    .yielded => self.coro_status = .suspended,
                    .done => |ret| {
                        self.coro_status = .completed;
                        self.result_value = ret;
                    },
                }
                return raw_out;
            }
        }

        pub const resumeNext = if (Input == void) struct {
            pub fn resumeNext(self: *Self) ResumeResult {
                return self.resumeWith({});
            }
        }.resumeNext else void;

        /// Iterator adapter (`?Yield`) for `while (co.next()) |v|` and `Sequence`.
        pub const next = if (is_sequence_compatible) struct {
            pub fn next(self: *Self) ?Yield {
                if (self.coro_status == .completed) return null;
                switch (self.resumeWith({})) {
                    .yielded => |v| return v,
                    .done => return null,
                }
            }
        }.next else void;

        /// Wraps this stackless coroutine in a lazy Kotlin-style `Sequence`.
        pub const seq = if (is_sequence_compatible) struct {
            pub fn seq(self: Self) collections.Sequence(Self) {
                if (comptime !config.enable_collections) @compileError("seq requires -Dcollections=true");
                return .{ .iter = self };
            }
        }.seq else void;
    };
}

/// Constructs a stackless `Coro(@TypeOf(machine))` from an initial state-machine value.
pub fn makeCoro(machine: anytype) Coro(@TypeOf(machine)) {
    return Coro(@TypeOf(machine)).init(machine);
}

fn StoredStep(comptime StepCallable: type) type {
    return switch (@typeInfo(StepCallable)) {
        .@"fn" => *const StepCallable,
        else => StepCallable,
    };
}

inline fn toStoredStep(step_fn: anytype) StoredStep(@TypeOf(step_fn)) {
    return switch (@typeInfo(@TypeOf(step_fn))) {
        .@"fn" => &step_fn,
        else => step_fn,
    };
}

fn StepReturnType(comptime StepCallable: type, comptime State: type, comptime ExtraArg: type) type {
    switch (@typeInfo(StepCallable)) {
        .@"fn" => |f| {
            if (f.return_type) |rt| return rt;
            if (ExtraArg == void) return @TypeOf(@as(*const StepCallable, undefined)(@as(*State, undefined)));
            return @TypeOf(@as(*const StepCallable, undefined)(@as(*State, undefined), @as(ExtraArg, undefined)));
        },
        .pointer => |p| switch (@typeInfo(p.child)) {
            .@"fn" => |f| {
                if (f.return_type) |rt| return rt;
                if (ExtraArg == void) return @TypeOf(@as(StepCallable, undefined)(@as(*State, undefined)));
                return @TypeOf(@as(StepCallable, undefined)(@as(*State, undefined), @as(ExtraArg, undefined)));
            },
            else => @compileError("Expected callable function or closure for coroutine step"),
        },
        .@"struct" => {
            if (@hasDecl(StepCallable, "call")) {
                const finfo = @typeInfo(@TypeOf(StepCallable.call)).@"fn";
                if (finfo.return_type) |rt| return rt;
                const p0 = finfo.param_types[0];
                const SelfArg = if (p0 != null and @typeInfo(p0.?) == .pointer) *const StepCallable else StepCallable;
                if (ExtraArg == void) {
                    return @TypeOf(@call(.auto, StepCallable.call, .{ @as(SelfArg, undefined), @as(*State, undefined) }));
                }
                return @TypeOf(@call(.auto, StepCallable.call, .{ @as(SelfArg, undefined), @as(*State, undefined), @as(ExtraArg, undefined) }));
            }
            if (@hasDecl(StepCallable, "_")) {
                const finfo = @typeInfo(@TypeOf(StepCallable._)).@"fn";
                if (finfo.return_type) |rt| return rt;
                const Args = if (ExtraArg == void) @Tuple(&.{*State}) else @Tuple(&.{ *State, ExtraArg });
                return @TypeOf(@call(.auto, StepCallable._, @as(Args, undefined)));
            }
            @compileError("Coroutine callable struct must declare `pub fn call` or `pub fn _`");
        },
        else => @compileError("Expected callable function or lambda, found " ++ @typeName(StepCallable)),
    }
}

inline fn invokeStep1(step_fn: anytype, state_ptr: anytype) StepReturnType(@TypeOf(step_fn), @typeInfo(@TypeOf(state_ptr)).pointer.child, void) {
    const S = @TypeOf(step_fn);
    switch (@typeInfo(S)) {
        .@"fn", .pointer => return step_fn(state_ptr),
        .@"struct" => {
            if (comptime @hasDecl(S, "call")) {
                const finfo = @typeInfo(@TypeOf(S.call)).@"fn";
                const p0 = finfo.param_types[0];
                if (comptime p0 != null and @typeInfo(p0.?) == .pointer) {
                    return @call(.auto, S.call, .{ &step_fn, state_ptr });
                }
                return @call(.auto, S.call, .{ step_fn, state_ptr });
            }
            return @call(.auto, S._, .{state_ptr});
        },
        else => unreachable,
    }
}

inline fn invokeStep2(step_fn: anytype, state_ptr: anytype, cx: anytype) StepReturnType(@TypeOf(step_fn), @typeInfo(@TypeOf(state_ptr)).pointer.child, @TypeOf(cx)) {
    const S = @TypeOf(step_fn);
    switch (@typeInfo(S)) {
        .@"fn", .pointer => return step_fn(state_ptr, cx),
        .@"struct" => {
            if (comptime @hasDecl(S, "call")) {
                const finfo = @typeInfo(@TypeOf(S.call)).@"fn";
                const p0 = finfo.param_types[0];
                if (comptime p0 != null and @typeInfo(p0.?) == .pointer) {
                    return @call(.auto, S.call, .{ &step_fn, state_ptr, cx });
                }
                return @call(.auto, S.call, .{ step_fn, state_ptr, cx });
            }
            return @call(.auto, S._, .{ state_ptr, cx });
        },
        else => unreachable,
    }
}

/// Compact stackless iterator/generator built directly from an initial state value and callable `(*State) -> ?Item`.
pub fn Generator(comptime State: type, comptime StepCallable: type) type {
    const Ret = StepReturnType(StepCallable, State, void);
    if (@typeInfo(Ret) != .optional) {
        @compileError("unfold step function must return ?Item, found " ++ @typeName(Ret));
    }
    const ChildItem = @typeInfo(Ret).optional.child;

    return struct {
        const Self = @This();
        pub const Item = ChildItem;

        state: State,
        step_fn: StepCallable,
        exhausted: bool = false,

        pub fn next(self: *Self) ?Item {
            if (self.exhausted) return null;
            if (invokeStep1(self.step_fn, &self.state)) |v| {
                return v;
            }
            self.exhausted = true;
            return null;
        }

        pub fn seq(self: Self) collections.Sequence(Self) {
            if (comptime !config.enable_collections) @compileError("seq requires -Dcollections=true");
            return .{ .iter = self };
        }
    };
}

/// Creates a zero-allocation stackless generator from `initial` state and callable `(*State) -> ?Item`.
pub fn unfold(initial: anytype, step_fn: anytype) Generator(@TypeOf(initial), StoredStep(@TypeOf(step_fn))) {
    return .{ .state = initial, .step_fn = toStoredStep(step_fn) };
}

fn GenCtxType(comptime StepCallable: type) type {
    switch (@typeInfo(StepCallable)) {
        .@"fn" => |fn_info| {
            if (fn_info.param_types.len != 2) {
                @compileError("gen step_fn must have signature (*State, *StepCtx(Y, R)) -> [!]Poll(Y, R)");
            }
            return fn_info.param_types[1] orelse @compileError("gen ctx parameter cannot be generic");
        },
        .pointer => |p| {
            const fn_info = @typeInfo(p.child).@"fn";
            if (fn_info.param_types.len != 2) {
                @compileError("gen step_fn must have signature (*State, *StepCtx(Y, R)) -> [!]Poll(Y, R)");
            }
            return fn_info.param_types[1] orelse @compileError("gen ctx parameter cannot be generic");
        },
        .@"struct" => {
            if (@hasDecl(StepCallable, "call")) {
                const fn_info = @typeInfo(@TypeOf(StepCallable.call)).@"fn";
                if (fn_info.param_types.len != 3) {
                    @compileError("gen lambda must have 2 parameters (*State, *StepCtx(Y, R))");
                }
                return fn_info.param_types[2] orelse @compileError("gen ctx parameter must be typed `*StepCtx(Y, R)`");
            }
            if (@hasDecl(StepCallable, "_")) {
                const fn_info = @typeInfo(@TypeOf(StepCallable._)).@"fn";
                if (fn_info.param_types.len != 2) {
                    @compileError("gen step_fn must have signature (*State, *StepCtx(Y, R)) -> [!]Poll(Y, R)");
                }
                return fn_info.param_types[1] orelse @compileError("gen ctx parameter must be typed `*StepCtx(Y, R)`");
            }
            @compileError("gen callable struct must declare `pub fn call` or `pub fn _`");
        },
        else => @compileError("Unsupported gen callable type: " ++ @typeName(StepCallable)),
    }
}

fn GenWrapper(comptime State: type, comptime StepCallable: type) type {
    const CtxPtr = GenCtxType(StepCallable);
    const Ret = StepReturnType(StepCallable, State, CtxPtr);
    return struct {
        inner: State,
        step_fn: StepCallable,

        pub fn step(self: *@This(), cx: CtxPtr) Ret {
            return invokeStep2(self.step_fn, &self.inner, cx);
        }
    };
}

/// Wraps a `(*State, *StepCtx(Y, R)) -> [!]Poll(Y, R)` callable or lambda into a `Coro`.
pub fn gen(initial: anytype, step_fn: anytype) Coro(GenWrapper(@TypeOf(initial), StoredStep(@TypeOf(step_fn)))) {
    const S = StoredStep(@TypeOf(step_fn));
    return Coro(GenWrapper(@TypeOf(initial), S)).init(.{ .inner = initial, .step_fn = toStoredStep(step_fn) });
}
