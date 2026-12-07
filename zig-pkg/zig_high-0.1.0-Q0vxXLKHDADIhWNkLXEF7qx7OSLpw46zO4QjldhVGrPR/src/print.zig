//! Thread-safe variadic `print`, `println`, and `printfln` pretty-printer.
//! Automatically formats `String`, `Symbol`, slices, `List`, `Map`, `Set`, optionals, and structs.

const std = @import("std");
const builtin = @import("builtin");
const config = @import("config");
const runtime = @import("runtime");

const str_mod = if (config.enable_strings) @import("str") else struct {
    pub const String = opaque {};
};
const dod_mod = if (config.enable_dod) @import("dod") else struct {
    pub const Symbol = opaque {};
};

var stdout_mutex: std.Io.Mutex = .init;

fn isByteString(comptime T: type) bool {
    if (T == []const u8 or T == []u8 or T == [:0]const u8 or T == [:0]u8) return true;
    return switch (@typeInfo(T)) {
        .pointer => |p| p.size == .one and switch (@typeInfo(p.child)) {
            .array => |arr| arr.child == u8,
            else => false,
        },
        .array => |arr| arr.child == u8,
        else => false,
    };
}

fn isListType(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and
        @hasField(T, "raw") and
        @hasDecl(T, "constItems") and
        @hasDecl(T, "appendFallible");
}

fn isSetType(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and
        @hasField(T, "raw") and
        @hasDecl(T, "items") and
        @hasDecl(T, "isSubsetOf");
}

fn isMapType(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and
        @hasField(T, "raw") and
        @hasDecl(T, "keys") and
        @hasDecl(T, "constValues");
}

fn hasCustomFormat(comptime T: type) bool {
    const ti = @typeInfo(T);
    if (ti != .@"struct" and ti != .@"union") return false;
    if (!@hasDecl(T, "format")) return false;
    const f_info = @typeInfo(@TypeOf(T.format));
    if (f_info != .@"fn") return false;
    if (f_info.@"fn".param_types.len != 2) return false;
    return (f_info.@"fn".param_types[1] orelse void) == *std.Io.Writer;
}

pub fn writeValue(w: *std.Io.Writer, val: anytype) std.Io.Writer.Error!void {
    const T = @TypeOf(val);

    if (comptime config.enable_strings and T == str_mod.String) {
        try w.writeAll(val.bytes());
        return;
    }

    if (comptime config.enable_dod and T == dod_mod.Symbol) {
        if (val.isGlobal()) {
            try w.writeAll(val.slice());
        } else {
            try w.print("Symbol({d})", .{val.toInt()});
        }
        return;
    }

    if (comptime isByteString(T)) {
        const bytes: []const u8 = switch (@typeInfo(T)) {
            .array => &val,
            else => val,
        };
        try w.writeAll(bytes);
        return;
    }

    if (comptime isListType(T)) {
        try w.writeByte('[');
        for (val.constItems(), 0..) |item, i| {
            if (i > 0) try w.writeAll(", ");
            try writeValue(w, item);
        }
        try w.writeByte(']');
        return;
    }

    if (comptime isSetType(T)) {
        try w.writeAll("Set{");
        for (val.items(), 0..) |item, i| {
            if (i > 0) try w.writeAll(", ");
            try writeValue(w, item);
        }
        try w.writeByte('}');
        return;
    }

    if (comptime isMapType(T)) {
        try w.writeByte('{');
        const ks = val.keys();
        const vs = val.constValues();
        for (ks, vs, 0..) |k, v, i| {
            if (i > 0) try w.writeAll(", ");
            try writeValue(w, k);
            try w.writeAll(": ");
            try writeValue(w, v);
        }
        try w.writeByte('}');
        return;
    }

    switch (@typeInfo(T)) {
        .void => try w.writeAll("void"),
        .bool => try w.writeAll(if (val) "true" else "false"),
        .int, .comptime_int => try w.print("{d}", .{val}),
        .float, .comptime_float => try w.print("{d}", .{val}),
        .@"enum" => try w.print(".{s}", .{@tagName(val)}),
        .optional => {
            if (val) |inner| {
                try writeValue(w, inner);
            } else {
                try w.writeAll("null");
            }
        },
        .array => {
            try w.writeByte('[');
            for (val, 0..) |item, i| {
                if (i > 0) try w.writeAll(", ");
                try writeValue(w, item);
            }
            try w.writeByte(']');
        },
        .pointer => |p| switch (p.size) {
            .slice => {
                try w.writeByte('[');
                for (val, 0..) |item, i| {
                    if (i > 0) try w.writeAll(", ");
                    try writeValue(w, item);
                }
                try w.writeByte(']');
            },
            else => try w.print("{any}", .{val}),
        },
        .@"struct" => |st| {
            if (comptime hasCustomFormat(T)) {
                try val.format(w);
                return;
            }
            if (st.is_tuple) {
                try w.writeByte('(');
                inline for (st.field_names, 0..) |fname, i| {
                    if (i > 0) try w.writeAll(", ");
                    try writeValue(w, @field(val, fname));
                }
                try w.writeByte(')');
            } else {
                try w.writeAll("{ ");
                inline for (st.field_names, 0..) |fname, i| {
                    if (i > 0) try w.writeAll(", ");
                    try w.print("{s}: ", .{fname});
                    try writeValue(w, @field(val, fname));
                }
                try w.writeAll(" }");
            }
        },
        .@"union" => |un| {
            if (comptime hasCustomFormat(T)) {
                try val.format(w);
                return;
            }
            if (un.tag_type != null) {
                const tag = std.meta.activeTag(val);
                try w.print(".{s}(", .{@tagName(tag)});
                inline for (un.field_names) |fname| {
                    if (std.mem.eql(u8, @tagName(tag), fname)) {
                        try writeValue(w, @field(val, fname));
                    }
                }
                try w.writeByte(')');
            } else {
                try w.print("{any}", .{val});
            }
        },
        else => try w.print("{any}", .{val}),
    }
}

fn emitBytes(bytes: []const u8) void {
    const io = if (config.is_ambient and !builtin.is_test) runtime.defaultIo() else std.Options.debug_io;
    stdout_mutex.lockUncancelable(io);
    defer stdout_mutex.unlock(io);
    std.Io.File.stdout().writeStreamingAll(io, bytes) catch {};
}

fn printImpl(args: anytype, newline: bool) void {
    var aw: std.Io.Writer.Allocating = .init(std.heap.smp_allocator);
    defer aw.deinit();

    const T = @TypeOf(args);
    switch (@typeInfo(T)) {
        .@"struct" => |st| {
            if (st.is_tuple) {
                inline for (st.field_names, 0..) |fname, i| {
                    if (i > 0) aw.writer.writeByte(' ') catch return;
                    writeValue(&aw.writer, @field(args, fname)) catch return;
                }
            } else {
                writeValue(&aw.writer, args) catch return;
            }
        },
        else => writeValue(&aw.writer, args) catch return,
    }
    if (newline) {
        aw.writer.writeByte('\n') catch return;
    }
    emitBytes(aw.written());
}

/// Prints a single value or space-separated tuple values to stdout (thread-safe).
pub fn print(val_or_tuple: anytype) void {
    printImpl(val_or_tuple, false);
}

/// Prints a single value or space-separated tuple values followed by a newline (`console.log`/`fmt.Println` style).
pub fn println(val_or_tuple: anytype) void {
    printImpl(val_or_tuple, true);
}

/// Formatted stdout print with trailing newline.
pub fn printfln(comptime fmt_str: []const u8, args: anytype) void {
    var aw: std.Io.Writer.Allocating = .init(std.heap.smp_allocator);
    defer aw.deinit();
    aw.writer.print(fmt_str, args) catch return;
    aw.writer.writeByte('\n') catch return;
    emitBytes(aw.written());
}
