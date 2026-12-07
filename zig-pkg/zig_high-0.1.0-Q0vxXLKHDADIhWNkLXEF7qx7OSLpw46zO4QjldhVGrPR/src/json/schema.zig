//! Comptime schema serializer, case-normalizing parser (`camelCase` <-> `snake_case`),
//! declarative `pub const json_meta` support, `std.json.Diagnostics` reporting,
//! and `.to(T)` conversion from dynamic `JsonValue` trees.

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const errors = if (config.enable_errors) @import("errors") else struct {};
const str_mod = if (config.enable_strings) @import("str") else struct {};
const col_mod = if (config.enable_collections) @import("collections") else struct {};
const jsonc = @import("jsonc.zig");
const value_mod = @import("value.zig");

pub const RenameRule = enum {
    none,
    camel_case,
    snake_case,
    kebab_case,
    pascal_case,
};

pub const FormatOptions = struct {
    pretty: bool = false,
    omit_null: bool = false,
    rename: RenameRule = .none,
};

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

fn isTableType(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and
        @hasField(T, "soa") and
        @hasDecl(T, "column") and
        @hasDecl(T, "constColumn");
}

fn isLeafStringOrSymbol(comptime T: type) bool {
    if (config.enable_strings and T == str_mod.String) return true;
    if (@typeInfo(T) == .@"enum" and @hasDecl(T, "isGlobal") and @hasDecl(T, "slice")) return true;
    if (@typeInfo(T) == .@"struct" and @hasDecl(T, "formatIsoBuf") and @hasField(T, "epoch_ns")) return true;
    if (config.enable_strings and config.enable_collections and @typeInfo(T) == .@"union" and @hasDecl(T, "is_json_value")) return true;
    return false;
}

fn convertCaseComptime(comptime name: []const u8, comptime rule: RenameRule) []const u8 {
    if (rule == .none or rule == .snake_case) return name;

    comptime var buf: [name.len * 2]u8 = undefined;
    comptime var out_len: usize = 0;

    switch (rule) {
        .kebab_case => {
            for (name) |c| {
                buf[out_len] = if (c == '_') '-' else c;
                out_len += 1;
            }
        },
        .camel_case, .pascal_case => {
            var cap_next = (rule == .pascal_case);
            for (name) |c| {
                if (c == '_') {
                    if (out_len > 0) cap_next = true;
                    continue;
                }
                if (cap_next) {
                    buf[out_len] = std.ascii.toUpper(c);
                    cap_next = false;
                } else {
                    buf[out_len] = c;
                }
                out_len += 1;
            }
        },
        .none, .snake_case => unreachable,
    }
    const final_copy = buf[0..out_len].*;
    return &final_copy;
}

fn explicitFieldRename(comptime StructT: type, comptime fname: []const u8) ?[]const u8 {
    if (@hasDecl(StructT, "json_meta") and @hasField(@TypeOf(StructT.json_meta), "fields")) {
        const FieldsT = @TypeOf(StructT.json_meta.fields);
        if (@hasField(FieldsT, fname)) {
            return @field(StructT.json_meta.fields, fname);
        }
    }
    return null;
}

fn structRenameRule(comptime StructT: type, comptime fallback: RenameRule) RenameRule {
    if (@hasDecl(StructT, "json_meta") and @hasField(@TypeOf(StructT.json_meta), "rename")) {
        return StructT.json_meta.rename;
    }
    return fallback;
}

fn shouldOmitNull(comptime StructT: type, fallback: bool) bool {
    if (@hasDecl(StructT, "json_meta") and @hasField(@TypeOf(StructT.json_meta), "omit_null")) {
        return StructT.json_meta.omit_null;
    }
    return fallback;
}

fn shouldSkipField(comptime StructT: type, comptime fname: []const u8) bool {
    if (@hasDecl(StructT, "json_meta") and @hasField(@TypeOf(StructT.json_meta), "skip")) {
        const SkipT = @TypeOf(StructT.json_meta.skip);
        if (@hasField(SkipT, fname)) {
            return @field(StructT.json_meta.skip, fname);
        }
    }
    return false;
}

fn wireFieldName(comptime StructT: type, comptime fname: []const u8, comptime fallback_rule: RenameRule) []const u8 {
    if (explicitFieldRename(StructT, fname)) |custom| return custom;
    return convertCaseComptime(fname, structRenameRule(StructT, fallback_rule));
}

/// Zero-allocation normalized identifier match (`"maxRetries"` == `"max-retries"` == `"max_retries"` == `"MaxRetries"`).
pub fn identMatchesNormalized(a: []const u8, b: []const u8) bool {
    var ia: usize = 0;
    var ib: usize = 0;
    var matched_chars: usize = 0;

    while (true) {
        while (ia < a.len and (a[ia] == '_' or a[ia] == '-')) : (ia += 1) {}
        while (ib < b.len and (b[ib] == '_' or b[ib] == '-')) : (ib += 1) {}
        if (ia >= a.len and ib >= b.len) return matched_chars > 0;
        if (ia >= a.len or ib >= b.len) return false;
        if (std.ascii.toLower(a[ia]) != std.ascii.toLower(b[ib])) return false;
        ia += 1;
        ib += 1;
        matched_chars += 1;
    }
}

// -----------------------------------------------------------------------------
// Schema-Aware Stringifier
// -----------------------------------------------------------------------------

pub fn stringifyWithAlloc(
    alloc: std.mem.Allocator,
    value: anytype,
    comptime opts: FormatOptions,
) std.mem.Allocator.Error!str_mod.String {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();

    var jw: std.json.Stringify = .{
        .writer = &aw.writer,
        .options = .{
            .whitespace = if (opts.pretty) .indent_2 else .minified,
            .emit_null_optional_fields = !opts.omit_null,
        },
    };
    writeSchemaValue(&jw, value, opts.omit_null, opts.rename) catch return error.OutOfMemory;

    var list = aw.toArrayList();
    errdefer list.deinit(alloc);
    const owned = try list.toOwnedSlice(alloc);
    return str_mod.String.adoptOwnedSlice(alloc, owned);
}

fn writeSchemaValue(
    jw: *std.json.Stringify,
    v: anytype,
    omit_null: bool,
    comptime rename_rule: RenameRule,
) std.json.Stringify.Error!void {
    const T = @TypeOf(v);

    if (comptime isLeafStringOrSymbol(T)) {
        return jw.write(v);
    }

    if (comptime isListType(T)) {
        try jw.beginArray();
        for (v.constItems()) |item| try writeSchemaValue(jw, item, omit_null, rename_rule);
        try jw.endArray();
        return;
    }

    if (comptime isSetType(T)) {
        try jw.beginArray();
        for (v.items()) |item| try writeSchemaValue(jw, item, omit_null, rename_rule);
        try jw.endArray();
        return;
    }

    if (comptime isTableType(T)) {
        try jw.beginArray();
        for (0..v.len()) |i| try writeSchemaValue(jw, v.get(i), omit_null, rename_rule);
        try jw.endArray();
        return;
    }

    if (comptime isMapType(T)) {
        if (comptime T.isStringKey()) {
            try jw.beginObject();
            for (v.keys(), v.constValues()) |*k, val| {
                try jw.objectField(T.keyAsSlice(k));
                try writeSchemaValue(jw, val, omit_null, rename_rule);
            }
            try jw.endObject();
        } else {
            try jw.beginArray();
            for (v.keys(), v.constValues()) |k, val| {
                try jw.beginArray();
                try writeSchemaValue(jw, k, omit_null, rename_rule);
                try writeSchemaValue(jw, val, omit_null, rename_rule);
                try jw.endArray();
            }
            try jw.endArray();
        }
        return;
    }

    switch (@typeInfo(T)) {
        .optional => {
            if (v) |inner| {
                try writeSchemaValue(jw, inner, omit_null, rename_rule);
            } else {
                try jw.write(null);
            }
        },
        .pointer => |p| switch (p.size) {
            .one => try writeSchemaValue(jw, v.*, omit_null, rename_rule),
            .slice => {
                if (p.child == u8) {
                    try jw.write(v);
                } else {
                    try jw.beginArray();
                    for (v) |item| try writeSchemaValue(jw, item, omit_null, rename_rule);
                    try jw.endArray();
                }
            },
            else => try jw.write(v),
        },
        .array => |arr| {
            if (arr.child == u8) {
                try jw.write(v);
            } else {
                try jw.beginArray();
                for (v) |item| try writeSchemaValue(jw, item, omit_null, rename_rule);
                try jw.endArray();
            }
        },
        .@"struct" => |st| {
            if (std.meta.hasFn(T, "jsonStringify")) {
                return v.jsonStringify(jw);
            }
            if (st.is_tuple) {
                try jw.beginArray();
                inline for (st.field_names) |fname| {
                    try writeSchemaValue(jw, @field(v, fname), omit_null, rename_rule);
                }
                try jw.endArray();
                return;
            }
            const eff_omit_null = shouldOmitNull(T, omit_null);
            try jw.beginObject();
            inline for (st.field_names, st.field_types) |fname, ftype| {
                if (comptime ftype == void or shouldSkipField(T, fname)) continue;
                var emit = true;
                if (@typeInfo(ftype) == .optional and eff_omit_null) {
                    if (@field(v, fname) == null) emit = false;
                }
                if (emit) {
                    const wire = comptime wireFieldName(T, fname, rename_rule);
                    try jw.objectField(wire);
                    try writeSchemaValue(jw, @field(v, fname), eff_omit_null, rename_rule);
                }
            }
            try jw.endObject();
        },
        else => try jw.write(v),
    }
}

// -----------------------------------------------------------------------------
// Lenient Case-Aware Scanner Parser
// -----------------------------------------------------------------------------

fn completeParseOptions(options: std.json.ParseOptions, force_alloc: bool, input_len: usize) std.json.ParseOptions {
    var eff = options;
    if (eff.max_value_len == null) eff.max_value_len = @max(input_len, std.json.default_max_value_len);
    eff.allocate = if (force_alloc) .alloc_always else (eff.allocate orelse .alloc_if_needed);
    return eff;
}

pub fn parseFromSliceCustom(
    comptime T: type,
    alloc: std.mem.Allocator,
    input: []const u8,
    options: std.json.ParseOptions,
    force_alloc_strings: bool,
) !std.json.Parsed(T) {
    var parsed: std.json.Parsed(T) = .{
        .arena = try alloc.create(std.heap.ArenaAllocator),
        .value = undefined,
    };
    errdefer alloc.destroy(parsed.arena);
    parsed.arena.* = std.heap.ArenaAllocator.init(alloc);
    errdefer parsed.arena.deinit();

    parsed.value = try parseFromSliceLeakyCustom(T, alloc, parsed.arena.allocator(), input, options, force_alloc_strings);
    return parsed;
}

pub fn parseFromSliceLeakyCustom(
    comptime T: type,
    scratch_alloc: std.mem.Allocator,
    arena_alloc: std.mem.Allocator,
    input: []const u8,
    options: std.json.ParseOptions,
    force_alloc_strings: bool,
) !T {
    const san = try jsonc.sanitize(scratch_alloc, input);
    defer san.deinit(scratch_alloc);

    if (comptime config.enable_errors) errors.clearError();

    const eff_opts = completeParseOptions(options, force_alloc_strings or san.isOwned(), san.slice.len);
    var scanner = std.json.Scanner.initCompleteInput(scratch_alloc, san.slice);
    defer scanner.deinit();

    var diag: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&diag);

    const val = parseSchemaValue(T, arena_alloc, &scanner, eff_opts) catch |err| {
        if (comptime config.enable_errors) {
            if (errors.lastError() == null) {
                return errors.fail(err, "JSON parse error at {d}:{d}: {s}", .{
                    diag.getLine(),
                    diag.getColumn(),
                    @errorName(err),
                });
            }
        }
        return err;
    };

    const end_tok = scanner.next() catch |err| {
        if (comptime config.enable_errors) {
            return errors.fail(err, "JSON parse error at {d}:{d}: {s}", .{
                diag.getLine(),
                diag.getColumn(),
                @errorName(err),
            });
        }
        return err;
    };
    if (end_tok != .end_of_document) {
        if (comptime config.enable_errors) {
            return errors.fail(error.UnexpectedToken, "trailing tokens after JSON value at {d}:{d}", .{
                diag.getLine(),
                diag.getColumn(),
            });
        }
        return error.UnexpectedToken;
    }

    return val;
}

fn freeScannerToken(alloc: std.mem.Allocator, tok: std.json.Token) void {
    switch (tok) {
        .allocated_string, .allocated_number => |s| alloc.free(s),
        else => {},
    }
}

fn parseSchemaValue(
    comptime T: type,
    alloc: std.mem.Allocator,
    scanner: *std.json.Scanner,
    options: std.json.ParseOptions,
) std.json.ParseError(std.json.Scanner)!T {
    if (comptime isLeafStringOrSymbol(T)) {
        return T.jsonParse(alloc, scanner, options);
    }

    if (comptime isListType(T)) {
        const ElemT = @typeInfo(@TypeOf(@as(T, undefined).raw.items)).pointer.child;
        if (.array_begin != try scanner.next()) return error.UnexpectedToken;
        var out = if (comptime config.is_ambient) T.init() else T.init(alloc);
        errdefer out.deinit();
        while (true) {
            switch (try scanner.peekNextTokenType()) {
                .array_end => {
                    _ = try scanner.next();
                    break;
                },
                else => try out.appendFallible(try parseSchemaValue(ElemT, alloc, scanner, options)),
            }
        }
        return out;
    }

    if (comptime isSetType(T)) {
        const ElemT = @typeInfo(@TypeOf(@as(T, undefined).items())).pointer.child;
        if (.array_begin != try scanner.next()) return error.UnexpectedToken;
        var out = if (comptime config.is_ambient) T.init() else T.init(alloc);
        errdefer out.deinit();
        while (true) {
            switch (try scanner.peekNextTokenType()) {
                .array_end => {
                    _ = try scanner.next();
                    break;
                },
                else => try out.addFallible(try parseSchemaValue(ElemT, alloc, scanner, options)),
            }
        }
        return out;
    }

    if (comptime isTableType(T)) {
        const RowT = @TypeOf(@as(T, undefined).get(0));
        if (.array_begin != try scanner.next()) return error.UnexpectedToken;
        var out = if (comptime config.is_ambient) T.init() else T.init(alloc);
        errdefer out.deinit();
        while (true) {
            switch (try scanner.peekNextTokenType()) {
                .array_end => {
                    _ = try scanner.next();
                    break;
                },
                else => _ = try out.insertFallible(try parseSchemaValue(RowT, alloc, scanner, options)),
            }
        }
        return out;
    }

    if (comptime isMapType(T)) {
        const K = @typeInfo(@TypeOf(@as(T, undefined).keys())).pointer.child;
        const V = @typeInfo(@TypeOf(@as(T, undefined).constValues())).pointer.child;
        var out = if (comptime config.is_ambient) T.init() else T.init(alloc);
        errdefer out.deinit();

        if (comptime T.isStringKey()) {
            if (.object_begin != try scanner.next()) return error.UnexpectedToken;
            while (true) {
                const tok = try scanner.nextAllocMax(alloc, options.allocate.?, options.max_value_len.?);
                switch (tok) {
                    .object_end => break,
                    inline .string, .allocated_string => |key_slice| {
                        const parsed_key: K = if (comptime K == []const u8)
                            key_slice
                        else if (comptime @typeInfo(K) == .@"struct" and @hasDecl(K, "fromWithAlloc"))
                            try K.fromWithAlloc(alloc, key_slice)
                        else
                            @compileError("Unsupported Map JSON key type");
                        const val = try parseSchemaValue(V, alloc, scanner, options);
                        try out.putFallible(parsed_key, val);
                    },
                    else => return error.UnexpectedToken,
                }
            }
        } else {
            if (.array_begin != try scanner.next()) return error.UnexpectedToken;
            while (true) {
                switch (try scanner.peekNextTokenType()) {
                    .array_end => {
                        _ = try scanner.next();
                        break;
                    },
                    else => {
                        if (.array_begin != try scanner.next()) return error.UnexpectedToken;
                        const k = try parseSchemaValue(K, alloc, scanner, options);
                        const v = try parseSchemaValue(V, alloc, scanner, options);
                        if (.array_end != try scanner.next()) return error.UnexpectedToken;
                        try out.putFallible(k, v);
                    },
                }
            }
        }
        return out;
    }

    switch (@typeInfo(T)) {
        .optional => |opt| {
            if (try scanner.peekNextTokenType() == .null) {
                _ = try scanner.next();
                return null;
            }
            return try parseSchemaValue(opt.child, alloc, scanner, options);
        },
        .pointer => |p| switch (p.size) {
            .slice => {
                if (p.child == u8) {
                    return std.json.innerParse(T, alloc, scanner, options);
                }
                if (.array_begin != try scanner.next()) return error.UnexpectedToken;
                var list: std.ArrayList(p.child) = .empty;
                errdefer list.deinit(alloc);
                while (true) {
                    switch (try scanner.peekNextTokenType()) {
                        .array_end => {
                            _ = try scanner.next();
                            break;
                        },
                        else => try list.append(alloc, try parseSchemaValue(p.child, alloc, scanner, options)),
                    }
                }
                return list.toOwnedSlice(alloc);
            },
            else => return std.json.innerParse(T, alloc, scanner, options),
        },
        .@"enum" => |en| {
            const tok = try scanner.nextAllocMax(alloc, .alloc_if_needed, options.max_value_len.?);
            defer freeScannerToken(alloc, tok);
            const slice = switch (tok) {
                inline .string, .allocated_string => |s| s,
                inline .number, .allocated_number => |s| {
                    const raw_int = std.fmt.parseInt(@TypeOf(@intFromEnum(@as(T, undefined))), s, 10) catch return error.InvalidEnumTag;
                    return std.enums.fromInt(T, raw_int) orelse error.InvalidEnumTag;
                },
                else => return error.UnexpectedToken,
            };
            if (std.meta.stringToEnum(T, slice)) |tag| return tag;
            inline for (en.field_names) |ename| {
                if (identMatchesNormalized(slice, ename)) {
                    return @field(T, ename);
                }
            }
            return error.InvalidEnumTag;
        },
        .@"struct" => |st| {
            if (std.meta.hasFn(T, "jsonParse")) {
                return T.jsonParse(alloc, scanner, options);
            }
            if (st.is_tuple) {
                if (.array_begin != try scanner.next()) return error.UnexpectedToken;
                var out: T = undefined;
                inline for (st.field_types, 0..) |ftype, i| {
                    out[i] = try parseSchemaValue(ftype, alloc, scanner, options);
                }
                if (.array_end != try scanner.next()) return error.UnexpectedToken;
                return out;
            }

            if (.object_begin != try scanner.next()) return error.UnexpectedToken;

            var out: T = undefined;
            var fields_seen: [st.field_names.len]bool = @splat(false);

            while (true) {
                var name_tok: ?std.json.Token = try scanner.nextAllocMax(alloc, .alloc_if_needed, options.max_value_len.?);
                const key_slice = switch (name_tok.?) {
                    inline .string, .allocated_string => |s| s,
                    .object_end => break,
                    else => return error.UnexpectedToken,
                };

                var matched = false;
                inline for (st.field_names, st.field_types, 0..) |fname, ftype, i| {
                    if (comptime ftype != void and !shouldSkipField(T, fname)) {
                        const is_hit = blk: {
                            if (comptime explicitFieldRename(T, fname)) |alias| {
                                if (std.mem.eql(u8, key_slice, alias)) break :blk true;
                            }
                            if (std.mem.eql(u8, key_slice, fname)) break :blk true;
                            break :blk identMatchesNormalized(key_slice, fname);
                        };
                        if (is_hit and !matched) {
                            freeScannerToken(alloc, name_tok.?);
                            name_tok = null;
                            matched = true;

                            if (fields_seen[i]) {
                                switch (options.duplicate_field_behavior) {
                                    .use_first => _ = try parseSchemaValue(ftype, alloc, scanner, options),
                                    .@"error" => return error.DuplicateField,
                                    .use_last => @field(out, fname) = try parseSchemaValue(ftype, alloc, scanner, options),
                                }
                            } else {
                                @field(out, fname) = try parseSchemaValue(ftype, alloc, scanner, options);
                                fields_seen[i] = true;
                            }
                        }
                    }
                }

                if (!matched) {
                    if (name_tok) |nt| freeScannerToken(alloc, nt);
                    if (options.ignore_unknown_fields) {
                        try scanner.skipValue();
                    } else {
                        if (comptime config.enable_errors) {
                            return errors.fail(error.UnknownField, "unknown JSON field '{s}' for {s}", .{ key_slice, @typeName(T) });
                        }
                        return error.UnknownField;
                    }
                }
            }

            inline for (st.field_names, st.field_types, st.field_attrs, 0..) |fname, ftype, fattr, i| {
                if (comptime ftype == void) continue;
                if (!fields_seen[i]) {
                    if (comptime fattr.defaultValue(ftype)) |def_val| {
                        @field(out, fname) = def_val;
                    } else if (@typeInfo(ftype) == .optional) {
                        @field(out, fname) = null;
                    } else {
                        if (comptime config.enable_errors) {
                            return errors.fail(error.MissingField, "missing required JSON field '{s}' on {s}", .{ fname, @typeName(T) });
                        }
                        return error.MissingField;
                    }
                }
            }

            return out;
        },
        else => return std.json.innerParse(T, alloc, scanner, options),
    }
}

// -----------------------------------------------------------------------------
// Dynamic JsonValue -> Typed `T` Materialization (`.to(T)`)
// -----------------------------------------------------------------------------

pub fn fromJsonValue(
    comptime T: type,
    alloc: std.mem.Allocator,
    v: *const value_mod.JsonValue,
) anyerror!T {
    if (comptime config.enable_strings and T == str_mod.String) {
        return switch (v.*) {
            .string => |*s| str_mod.String.fromWithAlloc(alloc, s.bytes()),
            else => error.UnexpectedToken,
        };
    }
    if (comptime @typeInfo(T) == .@"enum" and @hasDecl(T, "isGlobal") and @hasDecl(T, "slice")) {
        const dod = @import("dod");
        return switch (v.*) {
            .string => |*s| dod.sym(s.bytes()),
            else => error.UnexpectedToken,
        };
    }
    if (comptime @typeInfo(T) == .@"struct" and @hasDecl(T, "parseIso") and @hasField(T, "epoch_ns")) {
        return switch (v.*) {
            .string => |*s| T.parseIso(s.bytes()),
            else => error.UnexpectedToken,
        };
    }
    if (comptime isListType(T)) {
        const ElemT = @typeInfo(@TypeOf(@as(T, undefined).raw.items)).pointer.child;
        if (v.* != .array) return error.UnexpectedToken;
        var out = if (comptime config.is_ambient) T.init() else T.init(alloc);
        errdefer out.deinit();
        for (v.items()) |*item| try out.appendFallible(try fromJsonValue(ElemT, alloc, item));
        return out;
    }

    switch (@typeInfo(T)) {
        .bool => return v.asBool() orelse error.UnexpectedToken,
        .int => |info| {
            const raw = v.asInt() orelse return error.UnexpectedToken;
            return std.math.cast(T, raw) orelse return if (info.signedness == .unsigned and raw < 0) error.Overflow else error.Overflow;
        },
        .float => return @floatCast(v.asFloat() orelse return error.UnexpectedToken),
        .optional => |opt| {
            if (v.isNull()) return null;
            return try fromJsonValue(opt.child, alloc, v);
        },
        .@"enum" => |en| {
            const raw = v.asStr() orelse return error.UnexpectedToken;
            if (std.meta.stringToEnum(T, raw)) |tag| return tag;
            inline for (en.field_names) |ename| {
                if (identMatchesNormalized(raw, ename)) return @field(T, ename);
            }
            return error.InvalidEnumTag;
        },
        .pointer => |p| switch (p.size) {
            .slice => {
                if (p.child == u8) {
                    const s = v.asStr() orelse return error.UnexpectedToken;
                    return try alloc.dupe(u8, s);
                }
                if (v.* != .array) return error.UnexpectedToken;
                const items = v.items();
                const out = try alloc.alloc(p.child, items.len);
                for (items, 0..) |*it, idx| out[idx] = try fromJsonValue(p.child, alloc, it);
                return out;
            },
            else => return error.UnexpectedToken,
        },
        .@"struct" => |st| {
            if (v.* != .object) return error.UnexpectedToken;
            var out: T = undefined;
            inline for (st.field_names, st.field_types, st.field_attrs) |fname, ftype, fattr| {
                if (comptime ftype == void) continue;
                var found: ?*const value_mod.JsonValue = null;
                if (comptime !shouldSkipField(T, fname)) {
                    if (comptime explicitFieldRename(T, fname)) |alias| {
                        found = v.getRef(alias);
                    }
                    if (found == null) found = v.getRef(fname);
                    if (found == null) {
                        for (v.object.keys(), v.object.constValues()) |*ok, *ov| {
                            if (identMatchesNormalized(ok.bytes(), fname)) {
                                found = ov;
                                break;
                            }
                        }
                    }
                }
                if (found) |fv| {
                    @field(out, fname) = try fromJsonValue(ftype, alloc, fv);
                } else if (comptime fattr.defaultValue(ftype)) |def_val| {
                    @field(out, fname) = def_val;
                } else if (@typeInfo(ftype) == .optional) {
                    @field(out, fname) = null;
                } else {
                    return error.MissingField;
                }
            }
            return out;
        },
        else => return error.UnexpectedToken,
    }
}
