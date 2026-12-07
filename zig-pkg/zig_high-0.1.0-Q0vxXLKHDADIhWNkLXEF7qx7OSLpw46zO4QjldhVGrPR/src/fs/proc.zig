//! Ergonomic subprocess execution wrapping Zig 0.17 `std.process.run`.

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const errors = if (config.enable_errors) @import("errors") else struct {};
const str_mod = if (config.enable_strings) @import("str") else struct {};

pub const RunOpts = struct {
    argv: []const []const u8,
    cwd: std.process.Child.Cwd = .inherit,
    environ_map: ?*const std.process.Environ.Map = null,
    stdout_limit: std.Io.Limit = .unlimited,
    stderr_limit: std.Io.Limit = .unlimited,
    timeout: std.Io.Timeout = .none,
};

pub const CommandResult = struct {
    term: std.process.Child.Term,
    stdout: str_mod.String,
    stderr: str_mod.String,
    explicit_alloc: if (config.is_explicit) std.mem.Allocator else void = if (config.is_explicit) undefined else {},

    pub fn exitCode(self: *const CommandResult) ?u8 {
        return switch (self.term) {
            .exited => |code| code,
            else => null,
        };
    }

    pub fn ok(self: *const CommandResult) bool {
        return switch (self.term) {
            .exited => |code| code == 0,
            else => false,
        };
    }

    pub fn deinit(self: *CommandResult) void {
        const alloc = if (comptime config.is_ambient) runtime.atomicAllocator() else self.explicit_alloc;
        self.stdout.deinitWithAlloc(alloc);
        self.stderr.deinitWithAlloc(alloc);
    }
};

fn runImpl(alloc: std.mem.Allocator, io: std.Io, opts: RunOpts) !CommandResult {
    if (opts.argv.len == 0) {
        if (comptime config.enable_errors) {
            return errors.fail(error.EmptyArgv, "proc.run called with empty argv", .{});
        }
        return error.EmptyArgv;
    }

    const res = std.process.run(alloc, io, .{
        .argv = opts.argv,
        .cwd = opts.cwd,
        .environ_map = opts.environ_map,
        .stdout_limit = opts.stdout_limit,
        .stderr_limit = opts.stderr_limit,
        .timeout = opts.timeout,
    }) catch |err| {
        if (comptime config.enable_errors) {
            return errors.fail(err, "executing `{s}` failed ({s})", .{ opts.argv[0], @errorName(err) });
        }
        return err;
    };

    return .{
        .term = res.term,
        .stdout = str_mod.String.adoptOwnedSlice(alloc, res.stdout),
        .stderr = str_mod.String.adoptOwnedSlice(alloc, res.stderr),
        .explicit_alloc = if (comptime config.is_explicit) alloc else {},
    };
}

/// Runs `argv` and collects exited status, `stdout`, and `stderr`.
pub const run = if (!config.enable_strings) struct {} else if (config.is_ambient) struct {
    pub fn run(argv: []const []const u8) !CommandResult {
        return runImpl(runtime.atomicAllocator(), runtime.defaultIo(), .{ .argv = argv });
    }
}.run else struct {
    pub fn run(alloc: std.mem.Allocator, io: std.Io, argv: []const []const u8) !CommandResult {
        return runImpl(alloc, io, .{ .argv = argv });
    }
}.run;

/// Runs a subprocess with custom working directory, environment, limits, and timeout.
pub const runWith = if (!config.enable_strings) struct {} else if (config.is_ambient) struct {
    pub fn runWith(opts: RunOpts) !CommandResult {
        return runImpl(runtime.atomicAllocator(), runtime.defaultIo(), opts);
    }
}.runWith else struct {
    pub fn runWith(alloc: std.mem.Allocator, io: std.Io, opts: RunOpts) !CommandResult {
        return runImpl(alloc, io, opts);
    }
}.runWith;
