//! Ergonomic HTTP(S) client built atop Zig 0.17 `std.http.Client`.

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const errors = if (config.enable_errors) @import("errors") else struct {};
const str_mod = if (config.enable_strings) @import("str") else struct {};
const json_mod = if (config.enable_json) @import("json") else struct {};
const router = @import("router.zig");

pub const FetchOptions = struct {
    method: router.Method = .GET,
    headers: []const router.Header = &.{},
    body: ?[]const u8 = null,
};

pub const ClientResponse = struct {
    status: router.Status,
    body: str_mod.String,
    explicit_alloc: if (config.is_explicit) std.mem.Allocator else void = if (config.is_explicit) undefined else {},

    pub fn statusCode(self: *const ClientResponse) u16 {
        return @intFromEnum(self.status);
    }

    pub fn ok(self: *const ClientResponse) bool {
        const code = self.statusCode();
        return code >= 200 and code < 300;
    }

    pub fn deinit(self: *ClientResponse) void {
        const alloc = if (comptime config.is_ambient) runtime.defaultAllocator() else self.explicit_alloc;
        self.body.deinitWithAlloc(alloc);
    }

    pub const json = if (!config.enable_json) struct {} else if (config.is_ambient) struct {
        pub fn json(self: *const ClientResponse, comptime T: type) !T {
            return json_mod.parse(T, self.body.bytes());
        }
    }.json else struct {
        pub fn json(self: *const ClientResponse, alloc: std.mem.Allocator, comptime T: type) !json_mod.Parsed(T) {
            return json_mod.parse(alloc, T, self.body.bytes());
        }
    }.json;
};

fn fetchImpl(
    alloc: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    opts: FetchOptions,
) !ClientResponse {
    var client: std.http.Client = .{
        .allocator = alloc,
        .io = io,
    };
    defer client.deinit();

    var body_writer: std.Io.Writer.Allocating = .init(alloc);
    defer body_writer.deinit();

    const res = client.fetch(.{
        .location = .{ .url = url },
        .method = opts.method,
        .payload = opts.body,
        .extra_headers = opts.headers,
        .response_writer = &body_writer.writer,
    }) catch |err| {
        if (comptime config.enable_errors) {
            return errors.fail(err, "http {s} {s}: {s}", .{ @tagName(opts.method), url, @errorName(err) });
        }
        return err;
    };

    var list = body_writer.toArrayList();
    const owned = try list.toOwnedSlice(alloc);

    return .{
        .status = res.status,
        .body = str_mod.String.adoptOwnedSlice(alloc, owned),
        .explicit_alloc = if (comptime config.is_explicit) alloc else {},
    };
}

pub const fetch = if (config.is_ambient) struct {
    pub fn fetch(url: []const u8, opts: FetchOptions) !ClientResponse {
        return fetchImpl(runtime.defaultAllocator(), runtime.defaultIo(), url, opts);
    }
}.fetch else struct {
    pub fn fetch(alloc: std.mem.Allocator, io: std.Io, url: []const u8, opts: FetchOptions) !ClientResponse {
        return fetchImpl(alloc, io, url, opts);
    }
}.fetch;

pub const get = if (config.is_ambient) struct {
    pub fn get(url: []const u8) !ClientResponse {
        return fetchImpl(runtime.defaultAllocator(), runtime.defaultIo(), url, .{ .method = .GET });
    }
}.get else struct {
    pub fn get(alloc: std.mem.Allocator, io: std.Io, url: []const u8) !ClientResponse {
        return fetchImpl(alloc, io, url, .{ .method = .GET });
    }
}.get;

pub const post = if (config.is_ambient) struct {
    pub fn post(url: []const u8, content_type: []const u8, body: []const u8) !ClientResponse {
        return fetchImpl(runtime.defaultAllocator(), runtime.defaultIo(), url, .{
            .method = .POST,
            .headers = &.{.{ .name = "content-type", .value = content_type }},
            .body = body,
        });
    }
}.post else struct {
    pub fn post(alloc: std.mem.Allocator, io: std.Io, url: []const u8, content_type: []const u8, body: []const u8) !ClientResponse {
        return fetchImpl(alloc, io, url, .{
            .method = .POST,
            .headers = &.{.{ .name = "content-type", .value = content_type }},
            .body = body,
        });
    }
}.post;

pub const postJson = if (!config.enable_json) struct {} else if (config.is_ambient) struct {
    pub fn postJson(url: []const u8, value: anytype) !ClientResponse {
        const alloc = runtime.defaultAllocator();
        const encoded = try std.json.Stringify.valueAlloc(alloc, value, .{});
        defer alloc.free(encoded);
        return post(url, "application/json", encoded);
    }
}.postJson else struct {
    pub fn postJson(alloc: std.mem.Allocator, io: std.Io, url: []const u8, value: anytype) !ClientResponse {
        const encoded = try std.json.Stringify.valueAlloc(alloc, value, .{});
        defer alloc.free(encoded);
        return post(alloc, io, url, "application/json", encoded);
    }
}.postJson;
