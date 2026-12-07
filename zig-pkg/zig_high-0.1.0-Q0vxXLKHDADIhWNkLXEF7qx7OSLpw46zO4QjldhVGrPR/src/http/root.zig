//! Pure-Zig data-oriented HTTP Router, Client, and concurrent Server built on `std.Io.net` & `std.http`.

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const errors = if (config.enable_errors) @import("errors") else struct {};
const str_mod = if (config.enable_strings) @import("str") else struct {};

pub const router = @import("router.zig");
pub const client = @import("client.zig");
pub const server = @import("server.zig");

pub const Method = router.Method;
pub const Status = router.Status;
pub const Header = router.Header;
pub const Param = router.Param;
pub const Request = router.Request;
pub const Response = router.Response;
pub const HandlerSig = router.HandlerSig;
pub const Handler = router.Handler;
pub const HandlerFn = router.HandlerFn;
pub const Router = router.Router;

pub const FetchOptions = client.FetchOptions;
pub const ClientResponse = client.ClientResponse;
pub const fetch = client.fetch;
pub const get = client.get;
pub const post = client.post;
pub const postJson = client.postJson;

pub const Server = server.Server;

// -----------------------------------------------------------------------------
// Unit Tests
// -----------------------------------------------------------------------------

test "Data-oriented Router matching (:param, *wildcard, query, JSON, error mapping)" {
    if (comptime config.enable_strings and config.enable_collections and config.enable_json) {
        const AppState = struct { hits: usize = 0 };
        var app_state: AppState = .{};

        var r = if (config.is_ambient) Router.init() else Router.init(std.testing.allocator);
        defer r.deinit();
        r.withState(&app_state);

        const handlers = struct {
            fn getUser(req: *Request) !Response {
                const st = req.state(AppState);
                st.hits += 1;
                const id = req.param("id").?;
                const fmt_q = req.queryParam("fmt") orelse "plain";
                return req.jsonResp(.ok, .{ .id = id, .fmt = fmt_q, .hits = st.hits });
            }

            fn echoPath(req: *Request) !Response {
                return req.text(.ok, req.param("rest").?);
            }

            fn failRoute(req: *Request) !Response {
                _ = req;
                if (comptime config.enable_errors) {
                    return errors.fail(error.DatabaseOffline, "replica #2 timed out", .{});
                }
                return error.DatabaseOffline;
            }
        };

        try config.asErrorUnion(r.get("/users/:id", handlers.getUser));
        try config.asErrorUnion(r.get("/files/*rest", handlers.echoPath));
        try config.asErrorUnion(r.get("/boom", handlers.failRoute));

        const alloc = if (config.is_ambient) runtime.defaultAllocator() else std.testing.allocator;

        var res1 = r.dispatch(alloc, .GET, "/users/42?fmt=short", &.{}, "");
        defer res1.deinit();
        try std.testing.expectEqual(Status.ok, res1.status);
        try std.testing.expect(std.mem.indexOf(u8, res1.body.bytes(), "\"id\":\"42\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, res1.body.bytes(), "\"fmt\":\"short\"") != null);
        try std.testing.expectEqual(@as(usize, 1), app_state.hits);

        var res2 = r.dispatch(alloc, .GET, "/files/assets/css/app.css", &.{}, "");
        defer res2.deinit();
        try std.testing.expectEqual(Status.ok, res2.status);
        try std.testing.expectEqualStrings("assets/css/app.css", res2.body.bytes());

        var res405 = r.dispatch(alloc, .POST, "/users/42", &.{}, "");
        defer res405.deinit();
        try std.testing.expectEqual(Status.method_not_allowed, res405.status);

        var res500 = r.dispatch(alloc, .GET, "/boom", &.{}, "");
        defer res500.deinit();
        try std.testing.expectEqual(Status.internal_server_error, res500.status);
        if (comptime config.enable_errors) {
            try std.testing.expect(std.mem.indexOf(u8, res500.body.bytes(), "replica #2 timed out") != null);
        }

        // Stateful captured route closure via func.bind
        const func = @import("func");
        const greeting_prefix: []const u8 = "hi";
        try config.asErrorUnion(r.get("/greet/:name", func.bind(.{ .prefix = greeting_prefix }, struct {
            fn handle(c: anytype, req: *Request) !Response {
                const who = req.param("name").?;
                return req.jsonResp(.ok, .{ .msg = c.prefix, .who = who });
            }
        }.handle)));

        var res_greet = r.dispatch(alloc, .GET, "/greet/zhigh", &.{}, "");
        defer res_greet.deinit();
        try std.testing.expectEqual(Status.ok, res_greet.status);
        try std.testing.expect(std.mem.indexOf(u8, res_greet.body.bytes(), "\"msg\":\"hi\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, res_greet.body.bytes(), "\"who\":\"zhigh\"") != null);
    }
}

test "Live loopback HTTP Server + Client GET and POST JSON round-trip" {
    if (comptime config.enable_strings and config.enable_collections and config.enable_json) {
        const io = if (config.is_ambient) runtime.defaultIo() else std.testing.io;
        const alloc = if (config.is_ambient) runtime.defaultAllocator() else std.testing.allocator;

        const EchoPayload = struct { msg: str_mod.String, count: i32 };
        const EchoReply = struct { greeted: str_mod.String, doubled: i32 };

        var r = if (config.is_ambient) Router.init() else Router.init(alloc);
        defer r.deinit();

        const handlers = struct {
            fn ping(req: *Request) !Response {
                const who = req.param("who") orelse "world";
                return req.text(.ok, who);
            }

            fn echo(req: *Request) !Response {
                const payload = try req.json(EchoPayload);
                return req.jsonResp(.created, .{
                    .greeted = payload.msg,
                    .doubled = payload.count * 2,
                });
            }
        };

        try config.asErrorUnion(r.get("/ping/:who", handlers.ping));
        try config.asErrorUnion(r.post("/echo", handlers.echo));

        var srv = if (config.is_ambient)
            try Server.listen("127.0.0.1", 0, &r)
        else
            try Server.listen(alloc, io, "127.0.0.1", 0, &r);
        defer srv.deinit();

        const server_thread = try std.Thread.spawn(.{}, struct {
            fn run(s: *Server) void {
                runtime.onThreadEnter();
                s.serve(2) catch {};
            }
        }.run, .{&srv});
        defer server_thread.join();

        var url_buf: [128]u8 = undefined;
        const url1 = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/ping/zig017", .{srv.port()});
        var resp1 = if (config.is_ambient)
            try get(url1)
        else
            try get(alloc, io, url1);
        defer resp1.deinit();

        try std.testing.expect(resp1.ok());
        try std.testing.expectEqualStrings("zig017", resp1.body.bytes());

        const url2 = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/echo", .{srv.port()});
        var resp2 = if (config.is_ambient)
            try postJson(url2, .{ .msg = "hi-zhigh", .count = @as(i32, 21) })
        else
            try postJson(alloc, io, url2, .{ .msg = "hi-zhigh", .count = @as(i32, 21) });
        defer resp2.deinit();

        try std.testing.expectEqual(Status.created, resp2.status);
        if (config.is_ambient) {
            const parsed = try resp2.json(EchoReply);
            try std.testing.expectEqualStrings("hi-zhigh", parsed.greeted.bytes());
            try std.testing.expectEqual(@as(i32, 42), parsed.doubled);
        } else {
            var parsed = try resp2.json(alloc, EchoReply);
            defer parsed.deinit();
            try std.testing.expectEqualStrings("hi-zhigh", parsed.value.greeted.bytes());
            try std.testing.expectEqual(@as(i32, 42), parsed.value.doubled);
        }
    }
}
