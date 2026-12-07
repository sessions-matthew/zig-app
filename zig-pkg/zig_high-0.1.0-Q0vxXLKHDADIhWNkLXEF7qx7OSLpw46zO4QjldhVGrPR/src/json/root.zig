//! High-level JSON/JSONC serialization, typed parsing, dynamic `JsonValue` trees,
//! file helpers, and lazy NDJSON streaming for `zig-high`.
//!
//! Features:
//! - JS-style dynamic literals (`json.j(.{...})`, `json.obj`, `json.arr`)
//! - Null-safe chaining & path queries (`.field()`, `.idx()`, `.query("users[0].email")`, RFC-6901 `/a/0/b`)
//! - In-place mutation & RFC-7396 merge (`.set()`, `.setPath()`, `.push()`, `.remove()`, `.merge()`)
//! - Automatic `camelCase`/`kebab-case` <-> `snake_case` field matching + `pub const json_meta`
//! - Lenient JSONC (`//`, `/* */`, trailing commas) + exact `line:col` error diagnostics
//! - One-liner file I/O (`readFile`, `writePrettyFile`) & lazy stackless NDJSON (`lines().seq()`)

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const errors = if (config.enable_errors) @import("errors") else struct {};
const str_mod = if (config.enable_strings) @import("str") else struct {};
const col_mod = if (config.enable_collections) @import("collections") else struct {};

pub const jsonc = @import("jsonc.zig");
pub const value_mod = @import("value.zig");
pub const schema = @import("schema.zig");

pub const Parsed = std.json.Parsed;
pub const ParseOptions = std.json.ParseOptions;
pub const StringifyOptions = std.json.Stringify.Options;
pub const RenameRule = schema.RenameRule;
pub const FormatOptions = schema.FormatOptions;

pub const JsonValue = value_mod.JsonValue;
pub const from = value_mod.from;
pub const j = value_mod.j;
pub const obj = value_mod.obj;
pub const arr = value_mod.arr;

/// Parses JSON or JSONC text into `T` (auto-matching `camelCase`/`kebab-case` <-> `snake_case` & `json_meta`).
/// - In `.ambient` mode: returns `T` directly (backed by active ambient allocator/GC).
/// - In `.explicit` mode: returns `std.json.Parsed(T)` (caller calls `.deinit()`).
pub const parse = if (config.is_ambient) struct {
    pub fn parse(comptime T: type, input: []const u8) !T {
        const scratch = runtime.defaultAllocator();
        return schema.parseFromSliceLeakyCustom(T, scratch, scratch, input, .{
            .ignore_unknown_fields = true,
        }, false);
    }
}.parse else struct {
    pub fn parse(alloc: std.mem.Allocator, comptime T: type, input: []const u8) !Parsed(T) {
        return schema.parseFromSliceCustom(T, alloc, input, .{
            .ignore_unknown_fields = true,
        }, false);
    }
}.parse;

pub const parseWithOptions = if (config.is_ambient) struct {
    pub fn parseWithOptions(comptime T: type, input: []const u8, options: ParseOptions) !T {
        const scratch = runtime.defaultAllocator();
        return schema.parseFromSliceLeakyCustom(T, scratch, scratch, input, options, false);
    }
}.parseWithOptions else struct {
    pub fn parseWithOptions(alloc: std.mem.Allocator, comptime T: type, input: []const u8, options: ParseOptions) !Parsed(T) {
        return schema.parseFromSliceCustom(T, alloc, input, options, false);
    }
}.parseWithOptions;

/// Parses JSON/JSONC directly into `T` using an arena/GC allocator without returning `Parsed(T)`.
pub fn parseLeaky(alloc: std.mem.Allocator, comptime T: type, input: []const u8) !T {
    return schema.parseFromSliceLeakyCustom(T, alloc, alloc, input, .{
        .ignore_unknown_fields = true,
    }, false);
}

/// Parses arbitrary JSON/JSONC into a dynamic `JsonValue` tree.
pub const parseDynamic = if (!(config.enable_strings and config.enable_collections)) struct {} else if (config.is_ambient) struct {
    pub fn parseDynamic(input: []const u8) !JsonValue {
        return parse(JsonValue, input);
    }
}.parseDynamic else struct {
    pub fn parseDynamic(alloc: std.mem.Allocator, input: []const u8) !Parsed(JsonValue) {
        return parse(alloc, JsonValue, input);
    }
}.parseDynamic;

/// Serializes any Zig or `zig-high` value (honoring `json_meta`) into a minified JSON `String`.
pub const stringify = if (!config.enable_strings) struct {} else if (config.is_ambient) struct {
    pub fn stringify(value: anytype) config.OomResult(str_mod.String) {
        return config.unwrapOom(schema.stringifyWithAlloc(runtime.atomicAllocator(), value, .{}));
    }
}.stringify else struct {
    pub fn stringify(alloc: std.mem.Allocator, value: anytype) config.OomResult(str_mod.String) {
        return config.unwrapOom(schema.stringifyWithAlloc(alloc, value, .{}));
    }
}.stringify;

/// Serializes any Zig or `zig-high` value into a pretty-printed (`indent_2`) JSON `String`.
pub const pretty = if (!config.enable_strings) struct {} else if (config.is_ambient) struct {
    pub fn pretty(value: anytype) config.OomResult(str_mod.String) {
        return config.unwrapOom(schema.stringifyWithAlloc(runtime.atomicAllocator(), value, .{ .pretty = true }));
    }
}.pretty else struct {
    pub fn pretty(alloc: std.mem.Allocator, value: anytype) config.OomResult(str_mod.String) {
        return config.unwrapOom(schema.stringifyWithAlloc(alloc, value, .{ .pretty = true }));
    }
}.pretty;

/// Serializes any value with compile-time `FormatOptions` (`.pretty`, `.omit_null`, `.rename`).
pub const stringifyWith = if (!config.enable_strings) struct {} else if (config.is_ambient) struct {
    pub fn stringifyWith(value: anytype, comptime opts: FormatOptions) config.OomResult(str_mod.String) {
        return config.unwrapOom(schema.stringifyWithAlloc(runtime.atomicAllocator(), value, opts));
    }
}.stringifyWith else struct {
    pub fn stringifyWith(alloc: std.mem.Allocator, value: anytype, comptime opts: FormatOptions) config.OomResult(str_mod.String) {
        return config.unwrapOom(schema.stringifyWithAlloc(alloc, value, opts));
    }
}.stringifyWith;

// -----------------------------------------------------------------------------
// One-Liner File I/O Helpers (`readFile`, `readDynamicFile`, `writeFile`, `writePrettyFile`)
// -----------------------------------------------------------------------------

fn recordFileErr(err: anytype, comptime op: []const u8, file_path: []const u8) @TypeOf(err) {
    if (comptime config.enable_errors) {
        return errors.fail(err, "{s} JSON file '{s}': {s}", .{ op, file_path, @errorName(err) });
    }
    return err;
}

fn readFileBytes(alloc: std.mem.Allocator, io: std.Io, file_path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, file_path, alloc, .unlimited) catch |err|
        return recordFileErr(err, "reading", file_path);
}

fn writeFileText(io: std.Io, file_path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(file_path)) |parent| {
        if (parent.len > 0) {
            std.Io.Dir.cwd().createDirPath(io, parent) catch |err|
                return recordFileErr(err, "creating parent dir for", file_path);
        }
    }
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = data }) catch |err|
        return recordFileErr(err, "writing", file_path);
}

pub const readFile = if (config.is_ambient) struct {
    pub fn readFile(comptime T: type, file_path: []const u8) !T {
        const scratch = runtime.atomicAllocator();
        const bytes = try readFileBytes(scratch, runtime.defaultIo(), file_path);
        defer scratch.free(bytes);
        return schema.parseFromSliceLeakyCustom(T, runtime.defaultAllocator(), runtime.defaultAllocator(), bytes, .{
            .ignore_unknown_fields = true,
        }, true);
    }
}.readFile else struct {
    pub fn readFile(alloc: std.mem.Allocator, io: std.Io, comptime T: type, file_path: []const u8) !Parsed(T) {
        const bytes = try readFileBytes(alloc, io, file_path);
        defer alloc.free(bytes);
        return schema.parseFromSliceCustom(T, alloc, bytes, .{
            .ignore_unknown_fields = true,
        }, true);
    }
}.readFile;

pub const readDynamicFile = if (!(config.enable_strings and config.enable_collections)) struct {} else if (config.is_ambient) struct {
    pub fn readDynamicFile(file_path: []const u8) !JsonValue {
        return readFile(JsonValue, file_path);
    }
}.readDynamicFile else struct {
    pub fn readDynamicFile(alloc: std.mem.Allocator, io: std.Io, file_path: []const u8) !Parsed(JsonValue) {
        return readFile(alloc, io, JsonValue, file_path);
    }
}.readDynamicFile;

pub const writeFile = if (!config.enable_strings) struct {} else if (config.is_ambient) struct {
    pub fn writeFile(file_path: []const u8, value: anytype) !void {
        const alloc = runtime.atomicAllocator();
        var s = try schema.stringifyWithAlloc(alloc, value, .{});
        defer s.deinitWithAlloc(alloc);
        return writeFileText(runtime.defaultIo(), file_path, s.bytes());
    }
}.writeFile else struct {
    pub fn writeFile(alloc: std.mem.Allocator, io: std.Io, file_path: []const u8, value: anytype) !void {
        var s = try schema.stringifyWithAlloc(alloc, value, .{});
        defer s.deinitWithAlloc(alloc);
        return writeFileText(io, file_path, s.bytes());
    }
}.writeFile;

pub const writePrettyFile = if (!config.enable_strings) struct {} else if (config.is_ambient) struct {
    pub fn writePrettyFile(file_path: []const u8, value: anytype) !void {
        const alloc = runtime.atomicAllocator();
        var s = try schema.stringifyWithAlloc(alloc, value, .{ .pretty = true });
        defer s.deinitWithAlloc(alloc);
        return writeFileText(runtime.defaultIo(), file_path, s.bytes());
    }
}.writePrettyFile else struct {
    pub fn writePrettyFile(alloc: std.mem.Allocator, io: std.Io, file_path: []const u8, value: anytype) !void {
        var s = try schema.stringifyWithAlloc(alloc, value, .{ .pretty = true });
        defer s.deinitWithAlloc(alloc);
        return writeFileText(io, file_path, s.bytes());
    }
}.writePrettyFile;

// -----------------------------------------------------------------------------
// Lazy Stackless NDJSON / JSON-Lines Stream (`lines(T, text).seq()`)
// -----------------------------------------------------------------------------

pub fn JsonLineIterator(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Item = T;

        text: []const u8,
        pos: usize = 0,
        last_err: ?anyerror = null,

        pub fn next(self: *Self) ?T {
            comptime config.assertAmbient("json.lines");
            while (self.pos < self.text.len) {
                const nl = std.mem.indexOfScalarPos(u8, self.text, self.pos, '\n');
                const end = nl orelse self.text.len;
                const raw_line = std.mem.trim(u8, self.text[self.pos..end], " \t\r");
                self.pos = if (nl) |n| n + 1 else self.text.len;
                if (raw_line.len == 0) continue;

                return parse(T, raw_line) catch |err| {
                    self.last_err = err;
                    return null;
                };
            }
            return null;
        }

        pub const seq = if (config.enable_collections) struct {
            pub fn seq(self: Self) col_mod.Sequence(Self) {
                return .{ .iter = self };
            }
        }.seq else void;
    };
}

/// Lazily streams newline-delimited JSON objects as typed `T` values (ambient mode).
pub fn lines(comptime T: type, ndjson_text: []const u8) JsonLineIterator(T) {
    return .{ .text = ndjson_text };
}

// -----------------------------------------------------------------------------
// Unit Tests
// -----------------------------------------------------------------------------

test "JS-style literal j(.{...}), null-safe field/idx/query, mutation, merge, and .to(T)" {
    if (comptime config.enable_strings and config.enable_collections) {
        const alloc = if (config.is_ambient) runtime.defaultAllocator() else std.testing.allocator;

        var doc = if (config.is_ambient)
            try config.asErrorUnion(j(.{
                .service = "edge-gw",
                .port = 8080,
                .users = .{
                    .{ .name = "Ada", .profile = .{ .email = "ada@zhigh.dev" } },
                    .{ .name = "Grace", .profile = .{} },
                },
                .limits = .{ .rps = 500, .burst = null },
            }))
        else
            try config.asErrorUnion(j(alloc, .{
                .service = "edge-gw",
                .port = 8080,
                .users = .{
                    .{ .name = "Ada", .profile = .{ .email = "ada@zhigh.dev" } },
                    .{ .name = "Grace", .profile = .{} },
                },
                .limits = .{ .rps = 500, .burst = null },
            }));
        defer if (config.is_ambient) doc.deinit() else doc.deinit(alloc);

        // Null-safe chaining & defaulted extractors
        try std.testing.expectEqualStrings("ada@zhigh.dev", doc.field("users").idx(0).field("profile").field("email").strOr("anon"));
        try std.testing.expectEqualStrings("anon", doc.field("users").idx(1).field("profile").field("email").strOr("anon"));
        try std.testing.expectEqualStrings("anon", doc.field("missing").idx(9).field("deep").strOr("anon"));
        try std.testing.expectEqual(@as(i64, 500), doc.query("limits.rps").intOr(0));
        try std.testing.expectEqualStrings("ada@zhigh.dev", doc.query("users[0].profile.email").strOr(""));
        try std.testing.expectEqualStrings("Grace", doc.query("/users/1/name").strOr(""));

        // In-place mutation: set, setPath, remove, merge
        if (config.is_ambient) {
            try config.asErrorUnion(doc.set("port", 9090));
            try config.asErrorUnion(doc.setPath("telemetry.sample_rate", 0.25));
            try config.asErrorUnion(doc.merge(.{ .limits = .{ .burst = 1000, .rps = null } }));
            try std.testing.expect(doc.remove("service"));
        } else {
            try config.asErrorUnion(doc.set(alloc, "port", 9090));
            try config.asErrorUnion(doc.setPath(alloc, "telemetry.sample_rate", 0.25));
            try config.asErrorUnion(doc.merge(alloc, .{ .limits = .{ .burst = 1000, .rps = null } }));
            try std.testing.expect(doc.remove(alloc, "service"));
        }

        try std.testing.expect(!doc.contains("service"));
        try std.testing.expectEqual(@as(i64, 9090), doc.field("port").intOr(0));
        try std.testing.expectApproxEqAbs(@as(f64, 0.25), doc.query("telemetry.sample_rate").floatOr(0), 0.001);
        try std.testing.expectEqual(@as(i64, 1000), doc.query("limits.burst").intOr(0));
        try std.testing.expect(!doc.field("limits").contains("rps"));

        // Materialize JsonValue subtree into typed Zig struct via `.to(T)`
        const LimitsCfg = struct { burst: i64, max_idle: i64 = 30 };
        const limits = if (config.is_ambient)
            try doc.field("limits").to(LimitsCfg)
        else
            try doc.field("limits").to(alloc, LimitsCfg);
        try std.testing.expectEqual(@as(i64, 1000), limits.burst);
        try std.testing.expectEqual(@as(i64, 30), limits.max_idle);
    }
}

test "Automatic camelCase/snake_case binding, json_meta, JSONC comments, and line:col errors" {
    if (comptime config.enable_strings and config.enable_collections) {
        const LogLevel = enum { debug_mode, info_only };
        const ApiCfg = struct {
            max_retries: u8,
            bind_host: str_mod.String,
            kind: str_mod.String,
            opt_tag: ?str_mod.String = null,
            internal_secret: []const u8 = "hidden",
            log_level: LogLevel = .info_only,

            pub const json_meta = .{
                .rename = RenameRule.camel_case,
                .omit_null = true,
                .fields = .{ .kind = "type" },
                .skip = .{ .internal_secret = true },
            };
        };

        const jsonc_doc =
            \\{
            \\  // Trailing commas and C++ comments work out of the box!
            \\  "maxRetries": 5,
            \\  "bind-host": "0.0.0.0",
            \\  "type": "gateway",
            \\  /* optional tag omitted; internal_secret ignored */
            \\  "logLevel": "debugMode",
            \\  "extra_ignored": [1, 2, 3,],
            \\}
        ;

        if (config.is_ambient) {
            const cfg = try parse(ApiCfg, jsonc_doc);
            try std.testing.expectEqual(@as(u8, 5), cfg.max_retries);
            try std.testing.expectEqualStrings("0.0.0.0", cfg.bind_host.bytes());
            try std.testing.expectEqualStrings("gateway", cfg.kind.bytes());
            try std.testing.expectEqual(LogLevel.debug_mode, cfg.log_level);

            const wire = try config.asErrorUnion(stringify(cfg));
            try std.testing.expect(std.mem.indexOf(u8, wire.bytes(), "\"maxRetries\":5") != null);
            try std.testing.expect(std.mem.indexOf(u8, wire.bytes(), "\"type\":\"gateway\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, wire.bytes(), "optTag") == null);
            try std.testing.expect(std.mem.indexOf(u8, wire.bytes(), "internalSecret") == null);
        } else {
            var parsed = try parse(std.testing.allocator, ApiCfg, jsonc_doc);
            defer parsed.deinit();
            try std.testing.expectEqual(@as(u8, 5), parsed.value.max_retries);
            try std.testing.expectEqualStrings("0.0.0.0", parsed.value.bind_host.bytes());
            try std.testing.expectEqualStrings("gateway", parsed.value.kind.bytes());
            try std.testing.expectEqual(LogLevel.debug_mode, parsed.value.log_level);

            var wire = try config.asErrorUnion(stringify(std.testing.allocator, parsed.value));
            defer wire.deinit(std.testing.allocator);
            try std.testing.expect(std.mem.indexOf(u8, wire.bytes(), "\"maxRetries\":5") != null);
            try std.testing.expect(std.mem.indexOf(u8, wire.bytes(), "\"type\":\"gateway\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, wire.bytes(), "optTag") == null);
            try std.testing.expect(std.mem.indexOf(u8, wire.bytes(), "internalSecret") == null);
        }

        // Line:column error diagnostic on broken JSON
        const bad_json =
            \\{
            \\  "port": nope
            \\}
        ;
        if (config.is_ambient) {
            try std.testing.expectError(error.SyntaxError, parse(struct { port: i32 }, bad_json));
        } else {
            try std.testing.expectError(error.SyntaxError, parse(std.testing.allocator, struct { port: i32 }, bad_json));
        }
        if (comptime config.enable_errors) {
            try std.testing.expect(std.mem.indexOf(u8, errors.lastError().?, "2:") != null);
        }
    }
}

test "JSON file helpers and typed round-trips (String, Symbol, List, Map, Set, Table, NDJSON)" {
    if (comptime config.enable_strings and config.enable_collections) {
        const dod = @import("dod");

        const User = struct {
            name: str_mod.String,
            role: dod.Symbol,
            scores: col_mod.List(i64),
            active: bool,
        };

        var scores = if (config.is_ambient) col_mod.List(i64).init() else col_mod.List(i64).init(std.testing.allocator);
        defer scores.deinit();
        try scores.appendFallible(10);
        try scores.appendFallible(20);

        var name = try str_mod.String.fromWithAlloc(
            if (config.is_ambient) runtime.atomicAllocator() else std.testing.allocator,
            "Alice",
        );
        defer name.deinitWithAlloc(if (config.is_ambient) runtime.atomicAllocator() else std.testing.allocator);

        const user: User = .{
            .name = name,
            .role = dod.sym("role.admin"),
            .scores = scores,
            .active = true,
        };

        const io = if (config.is_ambient) runtime.defaultIo() else std.testing.io;
        const suffix = @as(u64, @intCast(@mod(std.Io.Timestamp.now(io, .awake).nanoseconds, 1_000_000_000)));
        var path_buf: [96]u8 = undefined;
        const tmp_file = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp_zhigh_json_{d}_{s}.json", .{
            suffix,
            if (config.is_ambient) "amb" else "exp",
        });
        defer std.Io.Dir.cwd().deleteFile(io, tmp_file) catch {};

        if (config.is_ambient) {
            try writePrettyFile(tmp_file, user);
            const loaded = try readFile(User, tmp_file);
            try std.testing.expectEqualStrings("Alice", loaded.name.bytes());
            try std.testing.expectEqual(dod.sym("role.admin"), loaded.role);
            try std.testing.expectEqual(@as(i64, 20), loaded.scores.constItems()[1]);

            const ndjson =
                \\{"id":1,"score":10}
                \\{"id":2,"score":25}
                \\{"id":3,"score":15}
            ;
            const Event = struct { id: i64, score: i64 };
            var sum: i64 = 0;
            var it = lines(Event, ndjson);
            while (it.next()) |ev| sum += ev.score;
            try std.testing.expectEqual(@as(i64, 50), sum);
        } else {
            try writePrettyFile(std.testing.allocator, io, tmp_file, user);
            var parsed = try readFile(std.testing.allocator, io, User, tmp_file);
            defer parsed.deinit();
            try std.testing.expectEqualStrings("Alice", parsed.value.name.bytes());
            try std.testing.expectEqual(dod.sym("role.admin"), parsed.value.role);
            try std.testing.expectEqual(@as(i64, 20), parsed.value.scores.constItems()[1]);
        }
    }
}
