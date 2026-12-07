//! Comptime struct-driven CLI flag parser and environment helper battery (`zhigh.cli`, `zhigh.env`).
//! Inspects struct fields, default values, and optional `pub const shorts = .{ .port = 'p' };`
//! to generate flag parsers and help text cleanly in pure Zig 0.17.

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const errors = if (config.enable_errors) @import("errors") else struct {};
const str_mod = if (config.enable_strings) @import("str") else struct {};
const col_mod = if (config.enable_collections) @import("collections") else struct {};

pub const env = @import("env.zig");

pub const ParseError = error{
    HelpRequested,
    UnknownFlag,
    MissingArgument,
    MissingRequiredFlag,
    InvalidValue,
    OutOfMemory,
};

fn flagErr(err: ParseError, comptime fmt: []const u8, args: anytype) ParseError {
    if (comptime config.enable_errors) {
        return errors.fail(err, fmt, args);
    }
    return err;
}

fn matchFlagName(flag_name: []const u8, field_name: []const u8) bool {
    if (flag_name.len != field_name.len) return false;
    for (flag_name, field_name) |a, b| {
        if (a == b) continue;
        if (a == '-' and b == '_') continue;
        return false;
    }
    return true;
}

fn shortForField(comptime ArgsStruct: type, comptime field_name: []const u8) ?u8 {
    if (!@hasDecl(ArgsStruct, "shorts")) return null;
    const shorts_val = ArgsStruct.shorts;
    const SType = @TypeOf(shorts_val);
    if (@hasField(SType, field_name)) {
        return @field(shorts_val, field_name);
    }
    return null;
}

fn helpForField(comptime ArgsStruct: type, comptime field_name: []const u8) ?[]const u8 {
    if (!@hasDecl(ArgsStruct, "help")) return null;
    const help_val = ArgsStruct.help;
    const HType = @TypeOf(help_val);
    if (@hasField(HType, field_name)) {
        return @field(help_val, field_name);
    }
    return null;
}

fn positionalFieldForStruct(comptime ArgsStruct: type) ?[]const u8 {
    if (!@hasDecl(ArgsStruct, "positional")) return null;
    const p = ArgsStruct.positional;
    const name: []const u8 = switch (@typeInfo(@TypeOf(p))) {
        .enum_literal => @tagName(p),
        else => p,
    };
    const st = @typeInfo(ArgsStruct).@"struct";
    inline for (st.field_names) |fname| {
        if (std.mem.eql(u8, fname, name)) return fname;
    }
    @compileError("CLI positional field '" ++ name ++ "' does not exist on " ++ @typeName(ArgsStruct));
}

fn hasPositionalsListField(comptime ArgsStruct: type) bool {
    if (!@hasField(ArgsStruct, "positionals")) return false;
    return @FieldType(ArgsStruct, "positionals") == []const []const u8;
}

fn unwrapOptional(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |opt| opt.child,
        else => T,
    };
}

fn parseTypedValue(
    alloc: std.mem.Allocator,
    comptime TargetType: type,
    raw: []const u8,
    flag_label: []const u8,
) ParseError!TargetType {
    const Base = unwrapOptional(TargetType);
    if (Base == []const u8) {
        return try alloc.dupe(u8, raw);
    }
    if (comptime config.enable_strings and Base == str_mod.String) {
        return try str_mod.String.fromWithAlloc(alloc, raw);
    }
    return switch (@typeInfo(Base)) {
        .bool => {
            if (std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "1") or std.mem.eql(u8, raw, "yes")) return true;
            if (std.mem.eql(u8, raw, "false") or std.mem.eql(u8, raw, "0") or std.mem.eql(u8, raw, "no")) return false;
            return flagErr(error.InvalidValue, "invalid boolean '{s}' for --{s}", .{ raw, flag_label });
        },
        .int => std.fmt.parseInt(Base, raw, 10) catch
            return flagErr(error.InvalidValue, "invalid integer '{s}' for --{s}", .{ raw, flag_label }),
        .float => std.fmt.parseFloat(Base, raw) catch
            return flagErr(error.InvalidValue, "invalid float '{s}' for --{s}", .{ raw, flag_label }),
        .@"enum" => std.meta.stringToEnum(Base, raw) orelse
            return flagErr(error.InvalidValue, "invalid enum choice '{s}' for --{s}", .{ raw, flag_label }),
        else => @compileError("Unsupported CLI field type: " ++ @typeName(Base)),
    };
}

fn writeKebab(writer: *std.Io.Writer, snake: []const u8) std.Io.Writer.Error!void {
    for (snake) |ch| {
        try writer.writeByte(if (ch == '_') '-' else ch);
    }
}

/// Writes generated CLI usage & flag documentation for `ArgsStruct` into `writer`.
pub fn writeHelp(comptime ArgsStruct: type, writer: *std.Io.Writer, prog_name: []const u8) std.Io.Writer.Error!void {
    const st = @typeInfo(ArgsStruct).@"struct";
    try writer.print("Usage: {s} [options]", .{prog_name});
    if (comptime positionalFieldForStruct(ArgsStruct)) |pos_name| {
        try writer.print(" [<{s}>]", .{pos_name});
    } else if (comptime hasPositionalsListField(ArgsStruct)) {
        try writer.writeAll(" [args...]");
    }
    try writer.writeAll("\n\nOptions:\n");
    inline for (st.field_names, st.field_types, st.field_attrs) |fname, ftype, fattr| {
        if (comptime ftype == void) continue;
        if (comptime hasPositionalsListField(ArgsStruct) and std.mem.eql(u8, fname, "positionals")) continue;
        try writer.writeAll("  ");
        if (comptime shortForField(ArgsStruct, fname)) |s| {
            try writer.print("-{c}, ", .{s});
        } else {
            try writer.writeAll("    ");
        }
        try writer.writeAll("--");
        try writeKebab(writer, fname);
        if (comptime unwrapOptional(ftype) != bool) {
            try writer.writeAll(" <value>");
        }
        if (comptime helpForField(ArgsStruct, fname)) |doc| {
            try writer.print("  {s}", .{doc});
        }
        if (comptime fattr.default_value_ptr == null and @typeInfo(ftype) != .optional) {
            try writer.writeAll(" (required)");
        }
        try writer.writeByte('\n');
    }
    try writer.writeAll("  -h, --help  Show this help message\n");
}

fn helpTextWithAlloc(alloc: std.mem.Allocator, comptime ArgsStruct: type, prog_name: []const u8) std.mem.Allocator.Error!str_mod.String {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    writeHelp(ArgsStruct, &aw.writer, prog_name) catch return error.OutOfMemory;
    return str_mod.String.fromWithAlloc(alloc, aw.written());
}

pub const helpText = if (!config.enable_strings) struct {} else if (config.is_ambient) struct {
    pub fn helpText(comptime ArgsStruct: type, prog_name: []const u8) config.OomResult(str_mod.String) {
        return config.unwrapOom(helpTextWithAlloc(runtime.atomicAllocator(), ArgsStruct, prog_name));
    }
}.helpText else struct {
    pub fn helpText(alloc: std.mem.Allocator, comptime ArgsStruct: type, prog_name: []const u8) config.OomResult(str_mod.String) {
        return config.unwrapOom(helpTextWithAlloc(alloc, ArgsStruct, prog_name));
    }
}.helpText;

fn parseSliceWithAlloc(
    alloc: std.mem.Allocator,
    comptime ArgsStruct: type,
    argv: []const []const u8,
) ParseError!ArgsStruct {
    const st = @typeInfo(ArgsStruct).@"struct";
    const pos_field = comptime positionalFieldForStruct(ArgsStruct);
    const has_pos_list = comptime hasPositionalsListField(ArgsStruct);

    var out: ArgsStruct = undefined;
    var assigned: [st.field_names.len]bool = @splat(false);
    var explicitly_set: [st.field_names.len]bool = @splat(false);

    inline for (st.field_names, st.field_types, st.field_attrs, 0..) |fname, ftype, fattr, i| {
        if (comptime has_pos_list and std.mem.eql(u8, fname, "positionals")) {
            @field(out, fname) = &.{};
            assigned[i] = true;
        } else if (comptime fattr.defaultValue(ftype)) |def_val| {
            @field(out, fname) = def_val;
            assigned[i] = true;
        } else if (@typeInfo(ftype) == .optional) {
            @field(out, fname) = null;
            assigned[i] = true;
        }
    }

    var positional_consumed = false;
    var after_double_dash = false;
    var positionals_buf: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (positionals_buf.items) |p_item| alloc.free(p_item);
        positionals_buf.deinit(alloc);
    }

    var idx: usize = 0;
    while (idx < argv.len) : (idx += 1) {
        const arg = argv[idx];
        if (!after_double_dash and std.mem.eql(u8, arg, "--")) {
            after_double_dash = true;
            continue;
        }
        if (!after_double_dash and (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h"))) {
            return error.HelpRequested;
        }

        if (!after_double_dash and std.mem.startsWith(u8, arg, "--no-")) {
            const name_part = arg[5..];
            var matched = false;
            inline for (st.field_names, st.field_types, 0..) |fname, ftype, i| {
                if (comptime unwrapOptional(ftype) == bool) {
                    if (matchFlagName(name_part, fname)) {
                        @field(out, fname) = false;
                        assigned[i] = true;
                        explicitly_set[i] = true;
                        matched = true;
                    }
                }
            }
            if (!matched) return flagErr(error.UnknownFlag, "unknown boolean negation flag '{s}'", .{arg});
            continue;
        }

        if (!after_double_dash and std.mem.startsWith(u8, arg, "--")) {
            const body = arg[2..];
            const eq_pos = std.mem.indexOfScalar(u8, body, '=');
            const flag_name = if (eq_pos) |p| body[0..p] else body;
            const inline_val: ?[]const u8 = if (eq_pos) |p| body[p + 1 ..] else null;

            var matched = false;
            inline for (st.field_names, st.field_types, 0..) |fname, ftype, i| {
                if (comptime ftype != void and !(has_pos_list and std.mem.eql(u8, fname, "positionals"))) {
                    if (matchFlagName(flag_name, fname)) {
                        matched = true;
                        const handled_bool = if (comptime unwrapOptional(ftype) == bool) blk_bool: {
                            if (inline_val == null) {
                                @field(out, fname) = true;
                                break :blk_bool true;
                            }
                            break :blk_bool false;
                        } else false;
                        if (!handled_bool) {
                            const val_slice = inline_val orelse blk: {
                                if (idx + 1 >= argv.len) {
                                    return flagErr(error.MissingArgument, "missing value for --{s}", .{flag_name});
                                }
                                idx += 1;
                                break :blk argv[idx];
                            };
                            @field(out, fname) = try parseTypedValue(alloc, ftype, val_slice, flag_name);
                        }
                        assigned[i] = true;
                        explicitly_set[i] = true;
                    }
                }
            }
            if (!matched) return flagErr(error.UnknownFlag, "unknown flag '{s}'", .{arg});
            continue;
        }

        if (!after_double_dash and arg.len == 2 and arg[0] == '-') {
            const short_ch = arg[1];
            var matched = false;
            inline for (st.field_names, st.field_types, 0..) |fname, ftype, i| {
                if (comptime shortForField(ArgsStruct, fname)) |sc| {
                    if (sc == short_ch) {
                        matched = true;
                        if (comptime unwrapOptional(ftype) == bool) {
                            @field(out, fname) = true;
                        } else {
                            if (idx + 1 >= argv.len) {
                                return flagErr(error.MissingArgument, "missing value for -{c}", .{short_ch});
                            }
                            idx += 1;
                            @field(out, fname) = try parseTypedValue(alloc, ftype, argv[idx], fname);
                        }
                        assigned[i] = true;
                        explicitly_set[i] = true;
                    }
                }
            }
            if (!matched) return flagErr(error.UnknownFlag, "unknown short flag '{s}'", .{arg});
            continue;
        }

        if (comptime pos_field) |pf| {
            if (!positional_consumed) {
                positional_consumed = true;
                inline for (st.field_names, st.field_types, 0..) |fname, ftype, i| {
                    if (comptime std.mem.eql(u8, fname, pf)) {
                        if (!explicitly_set[i]) {
                            @field(out, fname) = try parseTypedValue(alloc, ftype, arg, fname);
                        }
                        assigned[i] = true;
                    }
                }
                continue;
            }
        }
        if (comptime has_pos_list) {
            const duped = try alloc.dupe(u8, arg);
            errdefer alloc.free(duped);
            try positionals_buf.append(alloc, duped);
            continue;
        }

        return flagErr(error.UnknownFlag, "unexpected argument '{s}'", .{arg});
    }

    if (comptime has_pos_list) {
        if (positionals_buf.items.len > 0) {
            @field(out, "positionals") = try positionals_buf.toOwnedSlice(alloc);
        } else {
            positionals_buf.deinit(alloc);
        }
    }

    inline for (st.field_names, 0..) |fname, i| {
        if (!assigned[i]) {
            return flagErr(error.MissingRequiredFlag, "missing required flag --{s}", .{fname});
        }
    }

    return out;
}

/// Parses an explicit `argv` slice (excluding program name `argv[0]`) into `ArgsStruct`.
pub const parseSlice = if (config.is_ambient) struct {
    pub fn parseSlice(comptime ArgsStruct: type, argv: []const []const u8) ParseError!ArgsStruct {
        return parseSliceWithAlloc(runtime.atomicAllocator(), ArgsStruct, argv);
    }
}.parseSlice else struct {
    pub fn parseSlice(alloc: std.mem.Allocator, comptime ArgsStruct: type, argv: []const []const u8) ParseError!ArgsStruct {
        return parseSliceWithAlloc(alloc, ArgsStruct, argv);
    }
}.parseSlice;

/// Parses the current process CLI arguments into `ArgsStruct` (skipping `argv[0]`).
pub const parse = if (!(config.enable_strings and config.enable_collections)) struct {} else if (config.is_ambient) struct {
    pub fn parse(comptime ArgsStruct: type) ParseError!ArgsStruct {
        const alloc = runtime.atomicAllocator();
        var process_args = try env.argsWithAlloc(alloc, runtime.defaultIo());
        defer {
            for (process_args.items()) |*it| it.deinitWithAlloc(alloc);
            process_args.deinit();
        }
        if (process_args.len() <= 1) return parseSlice(ArgsStruct, &.{});
        var raw_slices = col_mod.List([]const u8).init();
        defer raw_slices.deinit();
        for (process_args.constItems()[1..]) |item| {
            raw_slices.appendFallible(item.bytes()) catch return error.OutOfMemory;
        }
        return parseSlice(ArgsStruct, raw_slices.constItems());
    }
}.parse else struct {
    pub fn parse(alloc: std.mem.Allocator, io: std.Io, comptime ArgsStruct: type) ParseError!ArgsStruct {
        var process_args = try env.argsWithAlloc(alloc, io);
        defer {
            for (process_args.items()) |*it| it.deinitWithAlloc(alloc);
            process_args.deinit();
        }
        if (process_args.len() <= 1) return parseSlice(alloc, ArgsStruct, &.{});
        var raw_slices = col_mod.List([]const u8).init(alloc);
        defer raw_slices.deinit();
        for (process_args.constItems()[1..]) |item| {
            try raw_slices.appendFallible(item.bytes());
        }
        return parseSlice(alloc, ArgsStruct, raw_slices.constItems());
    }
}.parse;

// -----------------------------------------------------------------------------
// Unit Tests
// -----------------------------------------------------------------------------

test "Comptime CLI flag parsing, short flags, kebab-case, defaults, and errors" {
    const Mode = enum { dev, prod };
    const ServerCli = struct {
        host: []const u8 = "127.0.0.1",
        port: u16,
        max_conns: u32 = 128,
        verbose: bool = false,
        mode: Mode = .dev,

        pub const shorts = .{
            .port = 'p',
            .verbose = 'v',
        };
        pub const help = .{
            .host = "Bind address",
            .port = "HTTP listen port",
            .max_conns = "Connection cap",
            .verbose = "Enable debug logs",
        };
    };

    const alloc = if (config.is_ambient) runtime.atomicAllocator() else std.testing.allocator;
    const args_ok: []const []const u8 = &.{ "-p", "8080", "--max-conns=512", "-v", "--mode", "prod" };
    const parsed = if (config.is_ambient)
        try parseSlice(ServerCli, args_ok)
    else
        try parseSlice(alloc, ServerCli, args_ok);

    try std.testing.expectEqualStrings("127.0.0.1", parsed.host);
    try std.testing.expectEqual(@as(u16, 8080), parsed.port);
    try std.testing.expectEqual(@as(u32, 512), parsed.max_conns);
    try std.testing.expect(parsed.verbose);
    try std.testing.expectEqual(Mode.prod, parsed.mode);

    // Missing required flag --port should fail with diagnostic context
    const missing_res = if (config.is_ambient)
        parseSlice(ServerCli, &.{"--verbose"})
    else
        parseSlice(alloc, ServerCli, &.{"--verbose"});
    try std.testing.expectError(error.MissingRequiredFlag, missing_res);
    if (comptime config.enable_errors) {
        try std.testing.expectEqualStrings("missing required flag --port", errors.lastError().?);
    }

    if (comptime config.enable_strings) {
        var help = if (config.is_ambient)
            try config.asErrorUnion(helpText(ServerCli, "my-svc"))
        else
            try config.asErrorUnion(helpText(alloc, ServerCli, "my-svc"));
        defer if (config.is_ambient) help.deinit() else help.deinit(alloc);

        try std.testing.expect(std.mem.indexOf(u8, help.bytes(), "--max-conns <value>") != null);
        try std.testing.expect(std.mem.indexOf(u8, help.bytes(), "-p, --port <value>") != null);
    }
}

test "CLI declarative positional field and positionals slice" {
    const EditorCli = struct {
        bench: bool = false,
        workspace: ?[]const u8 = null,

        pub const positional = .workspace;
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const p1 = if (config.is_ambient)
        try parseSlice(EditorCli, &.{ "/tmp/ws", "--bench" })
    else
        try parseSlice(a, EditorCli, &.{ "/tmp/ws", "--bench" });
    try std.testing.expect(p1.bench);
    try std.testing.expectEqualStrings("/tmp/ws", p1.workspace.?);

    // Explicit --workspace flag wins over positional argument.
    const p2 = if (config.is_ambient)
        try parseSlice(EditorCli, &.{ "/tmp/ignored", "--workspace", "/tmp/explicit" })
    else
        try parseSlice(a, EditorCli, &.{ "/tmp/ignored", "--workspace", "/tmp/explicit" });
    try std.testing.expectEqualStrings("/tmp/explicit", p2.workspace.?);

    const MultiCli = struct {
        verbose: bool = false,
        positionals: []const []const u8 = &.{},
        pub const shorts = .{ .verbose = 'v' };
    };
    const m = if (config.is_ambient)
        try parseSlice(MultiCli, &.{ "-v", "--", "--literal", "file.zig" })
    else
        try parseSlice(a, MultiCli, &.{ "-v", "--", "--literal", "file.zig" });
    try std.testing.expect(m.verbose);
    try std.testing.expectEqual(@as(usize, 2), m.positionals.len);
    try std.testing.expectEqualStrings("--literal", m.positionals[0]);
    try std.testing.expectEqualStrings("file.zig", m.positionals[1]);
}
