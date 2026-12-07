//! Zero-allocation thread-local rich error diagnostics for Zig error unions.
//! Allows returning native Zig `anyerror` values while preserving human-readable context
//! and up to `MAX_FRAMES` propagation frames per thread (`fail`, `wrap`, `lastError`).

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const str_mod = if (config.enable_strings) @import("str") else struct {};

pub const MAX_FRAMES: usize = 8;
pub const MSG_CAP: usize = 256;

pub const ErrorFrame = struct {
    err_name: []const u8 = "",
    file: []const u8 = "",
    line: u32 = 0,
    fn_name: []const u8 = "",
    msg_buf: [MSG_CAP]u8 = @splat(0),
    msg_len: u16 = 0,

    pub fn message(self: *const ErrorFrame) []const u8 {
        return self.msg_buf[0..self.msg_len];
    }

    pub fn format(self: *const ErrorFrame, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.file.len > 0 and self.line > 0) {
            try writer.print("{s} ({s}:{d} in {s}): {s}", .{
                self.err_name,
                self.file,
                self.line,
                self.fn_name,
                self.message(),
            });
        } else {
            try writer.print("{s}: {s}", .{ self.err_name, self.message() });
        }
    }
};

threadlocal var tls_frames: [MAX_FRAMES]ErrorFrame = @splat(ErrorFrame{});
threadlocal var tls_count: usize = 0;

fn pushFrame(
    src: ?std.builtin.SourceLocation,
    err: anyerror,
    comptime fmt: []const u8,
    args: anytype,
) void {
    if (tls_count >= MAX_FRAMES) {
        // Keep root cause at index 0, shift intermediate frames left.
        var i: usize = 1;
        while (i + 1 < MAX_FRAMES) : (i += 1) {
            tls_frames[i] = tls_frames[i + 1];
        }
        tls_count = MAX_FRAMES - 1;
    }

    var frame: ErrorFrame = .{
        .err_name = @errorName(err),
    };
    if (src) |loc| {
        frame.file = std.fs.path.basename(loc.file);
        frame.line = loc.line;
        frame.fn_name = loc.fn_name;
    }
    const formatted = std.fmt.bufPrint(&frame.msg_buf, fmt, args) catch frame.msg_buf[0..MSG_CAP];
    frame.msg_len = @intCast(formatted.len);

    tls_frames[tls_count] = frame;
    tls_count += 1;
}

/// Clears any recorded error chain and starts a new root cause error on the current thread.
pub fn fail(err: anytype, comptime fmt: []const u8, args: anytype) @TypeOf(err) {
    tls_count = 0;
    pushFrame(null, err, fmt, args);
    return err;
}

/// Starts a new root cause error capturing `@src()` file, line, and function name.
pub fn failAt(
    src: std.builtin.SourceLocation,
    err: anytype,
    comptime fmt: []const u8,
    args: anytype,
) @TypeOf(err) {
    tls_count = 0;
    pushFrame(src, err, fmt, args);
    return err;
}

/// Appends a contextual frame to the active thread-local error chain and returns `err`.
pub fn wrap(err: anytype, comptime fmt: []const u8, args: anytype) @TypeOf(err) {
    pushFrame(null, err, fmt, args);
    return err;
}

/// Appends a contextual frame with `@src()` location info and returns `err`.
pub fn wrapAt(
    src: std.builtin.SourceLocation,
    err: anytype,
    comptime fmt: []const u8,
    args: anytype,
) @TypeOf(err) {
    pushFrame(src, err, fmt, args);
    return err;
}

/// Returns the most recently recorded error message on this thread, or `null`.
pub fn lastError() ?[]const u8 {
    if (tls_count == 0) return null;
    return tls_frames[tls_count - 1].message();
}

/// Returns the root cause message (first recorded frame) on this thread, or `null`.
pub fn rootCause() ?[]const u8 {
    if (tls_count == 0) return null;
    return tls_frames[0].message();
}

/// Returns all recorded diagnostic frames (oldest = root cause, newest = outermost context).
pub fn frames() []const ErrorFrame {
    return tls_frames[0..tls_count];
}

/// Resets the thread-local error chain.
pub fn clearError() void {
    tls_count = 0;
}

pub fn writeTrace(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (tls_count == 0) {
        try writer.writeAll("(no error context)");
        return;
    }
    var idx = tls_count;
    while (idx > 0) {
        idx -= 1;
        if (idx + 1 < tls_count) try writer.writeAll("\n  caused by: ");
        try tls_frames[idx].format(writer);
    }
}

fn traceStringWithAlloc(alloc: std.mem.Allocator) std.mem.Allocator.Error!str_mod.String {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    writeTrace(&aw.writer) catch return error.OutOfMemory;
    return str_mod.String.fromWithAlloc(alloc, aw.written());
}

/// Renders the current thread-local error chain as a formatted `String`.
pub const traceString = if (!config.enable_strings) struct {} else if (config.is_ambient) struct {
    pub fn traceString() config.OomResult(str_mod.String) {
        return config.unwrapOom(traceStringWithAlloc(runtime.atomicAllocator()));
    }
}.traceString else struct {
    pub fn traceString(alloc: std.mem.Allocator) config.OomResult(str_mod.String) {
        return config.unwrapOom(traceStringWithAlloc(alloc));
    }
}.traceString;

// -----------------------------------------------------------------------------
// Unit Tests
// -----------------------------------------------------------------------------

test "Thread-local fail, wrap chain, and clearError" {
    clearError();
    try std.testing.expectEqual(@as(?[]const u8, null), lastError());

    const inner_err = failAt(@src(), error.InvalidConfig, "bad port {d}", .{99999});
    try std.testing.expectEqual(error.InvalidConfig, inner_err);
    try std.testing.expectEqualStrings("bad port 99999", rootCause().?);

    const outer_err = wrap(inner_err, "loading {s}", .{"server.json"});
    try std.testing.expectEqual(error.InvalidConfig, outer_err);
    try std.testing.expectEqualStrings("loading server.json", lastError().?);
    try std.testing.expectEqual(@as(usize, 2), frames().len);

    if (comptime config.enable_strings) {
        var rendered = if (config.is_ambient)
            try config.asErrorUnion(traceString())
        else
            try config.asErrorUnion(traceString(std.testing.allocator));
        defer if (config.is_ambient) rendered.deinit() else rendered.deinit(std.testing.allocator);

        try std.testing.expect(std.mem.indexOf(u8, rendered.bytes(), "loading server.json") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered.bytes(), "caused by:") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered.bytes(), "bad port 99999") != null);
    }

    clearError();
    try std.testing.expectEqual(@as(usize, 0), frames().len);
    try std.testing.expectEqual(@as(?[]const u8, null), lastError());
}
