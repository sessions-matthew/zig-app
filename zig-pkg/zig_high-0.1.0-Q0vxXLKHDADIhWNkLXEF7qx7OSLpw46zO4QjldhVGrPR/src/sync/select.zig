//! Typed `Select(CasesUnion)` multiplexer and one-liner `select(CasesUnion, .{ ... })` helper.

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const func = @import("func");

pub fn Select(comptime U: type) type {
    return struct {
        const Self = @This();
        pub const Field = std.meta.FieldEnum(U);

        inner: std.Io.Select(U),

        pub const init = if (config.is_ambient) struct {
            pub fn init(buffer: []U) Self {
                return .{ .inner = std.Io.Select(U).init(runtime.defaultIo(), buffer) };
            }
        }.init else struct {
            pub fn init(io: std.Io, buffer: []U) Self {
                return .{ .inner = std.Io.Select(U).init(io, buffer) };
            }
        }.init;

        pub fn on(
            self: *Self,
            comptime field: Field,
            comptime function: anytype,
            args: std.meta.ArgsTuple(@TypeOf(function)),
        ) std.Io.ConcurrentError!void {
            const Ret = @typeInfo(@TypeOf(function)).@"fn".return_type.?;
            const Args = @TypeOf(args);
            const Trampoline = struct {
                fn run(a: Args) Ret {
                    runtime.onThreadEnter();
                    return @call(.auto, function, a);
                }
            };
            return self.inner.concurrent(field, Trampoline.run, .{args});
        }

        pub fn onFn(
            self: *Self,
            comptime field: Field,
            callable: anytype,
        ) std.Io.ConcurrentError!void {
            const stored = func.traits.toStored(callable);
            const C = @TypeOf(stored);
            const Trampoline = struct {
                fn run(c: C) func.traits.ReturnType0(C) {
                    runtime.onThreadEnter();
                    return func.traits.call0(c);
                }
            };
            return self.inner.concurrent(field, Trampoline.run, .{stored});
        }

        pub fn wait(self: *Self) std.Io.Cancelable!U {
            return self.inner.await();
        }

        pub fn cancelDiscard(self: *Self) void {
            self.inner.cancelDiscard();
        }
    };
}

fn selectImpl(
    io: std.Io,
    comptime CasesUnion: type,
    branches: anytype,
) (std.Io.ConcurrentError || std.Io.Cancelable)!CasesUnion {
    const field_names = @typeInfo(@TypeOf(branches)).@"struct".field_names;
    var buf: [field_names.len]CasesUnion = undefined;
    var sel = Select(CasesUnion).init(io, &buf);
    defer sel.cancelDiscard();

    inline for (field_names) |fname| {
        const branch = @field(branches, fname);
        const tag = @field(Select(CasesUnion).Field, fname);
        switch (@typeInfo(@TypeOf(branch))) {
            .@"fn" => try sel.on(tag, branch, .{}),
            .@"struct" => |br_st| if (br_st.is_tuple)
                try sel.on(tag, branch[0], branch[1])
            else
                try sel.onFn(tag, branch),
            .pointer => try sel.onFn(tag, branch),
            else => @compileError("select branch must be a function, .{ fn, args_tuple }, or 0-arg callable"),
        }
    }
    return sel.wait();
}

fn selectAmbientImpl(
    comptime CasesUnion: type,
    branches: anytype,
) (std.Io.ConcurrentError || std.Io.Cancelable)!CasesUnion {
    const field_names = @typeInfo(@TypeOf(branches)).@"struct".field_names;
    var buf: [field_names.len]CasesUnion = undefined;
    var sel = Select(CasesUnion).init(&buf);
    defer sel.cancelDiscard();

    inline for (field_names) |fname| {
        const branch = @field(branches, fname);
        const tag = @field(Select(CasesUnion).Field, fname);
        switch (@typeInfo(@TypeOf(branch))) {
            .@"fn" => try sel.on(tag, branch, .{}),
            .@"struct" => |br_st| if (br_st.is_tuple)
                try sel.on(tag, branch[0], branch[1])
            else
                try sel.onFn(tag, branch),
            .pointer => try sel.onFn(tag, branch),
            else => @compileError("select branch must be a function, .{ fn, args_tuple }, or 0-arg callable"),
        }
    }
    return sel.wait();
}

/// Expression-style Go `select`: spawns all branch tasks concurrently, waits for the first
/// completion, cancels the rest cleanly, and returns the winning `CasesUnion` value.
pub const select = if (config.is_ambient) struct {
    pub fn select(
        comptime CasesUnion: type,
        branches: anytype,
    ) if (config.oom_panics) CasesUnion else (std.Io.ConcurrentError || std.Io.Cancelable)!CasesUnion {
        const res = selectAmbientImpl(CasesUnion, branches);
        if (comptime config.oom_panics) {
            return res catch |err| @panic(@errorName(err));
        } else {
            return res;
        }
    }
}.select else struct {
    pub fn select(
        io: std.Io,
        comptime CasesUnion: type,
        branches: anytype,
    ) (std.Io.ConcurrentError || std.Io.Cancelable)!CasesUnion {
        return selectImpl(io, CasesUnion, branches);
    }
}.select;
