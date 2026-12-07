//! Data-oriented HTTP router with `:param` and `*wildcard` segment matching,
//! query parsing, shared state pointer, typed JSON request/response helpers, and error trapping.

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const mem = @import("mem");
const func = @import("func");
const errors = if (config.enable_errors) @import("errors") else struct {};
const str_mod = if (config.enable_strings) @import("str") else struct {};
const col_mod = if (config.enable_collections) @import("collections") else struct {};
const json_mod = if (config.enable_json) @import("json") else struct {};

pub const Method = std.http.Method;
pub const Status = std.http.Status;
pub const Header = std.http.Header;

pub const Param = struct {
    key: []const u8,
    value: []const u8,
};

pub const Response = struct {
    status: Status = .ok,
    content_type: []const u8 = "text/plain; charset=utf-8",
    body: str_mod.String = .empty,
    headers: std.ArrayList(Header) = .empty,
    body_alloc: std.mem.Allocator = undefined,
    header_alloc: std.mem.Allocator = undefined,
    has_alloc: bool = false,

    pub fn deinit(self: *Response) void {
        if (!self.has_alloc) return;
        self.body.deinitWithAlloc(self.body_alloc);
        self.headers.deinit(self.header_alloc);
        self.has_alloc = false;
    }

    pub fn withHeader(self: *Response, name: []const u8, value: []const u8) std.mem.Allocator.Error!void {
        const h_alloc = if (self.has_alloc) self.header_alloc else runtime.defaultAllocator();
        if (!self.has_alloc) {
            self.body_alloc = runtime.atomicAllocator();
            self.header_alloc = h_alloc;
            self.has_alloc = true;
        }
        try self.headers.append(h_alloc, .{ .name = name, .value = value });
    }

    pub fn textWithAlloc(alloc: std.mem.Allocator, st: Status, content: []const u8) std.mem.Allocator.Error!Response {
        return .{
            .status = st,
            .content_type = "text/plain; charset=utf-8",
            .body = try str_mod.String.fromWithAlloc(alloc, content),
            .body_alloc = alloc,
            .header_alloc = alloc,
            .has_alloc = true,
        };
    }

    pub fn htmlWithAlloc(alloc: std.mem.Allocator, st: Status, content: []const u8) std.mem.Allocator.Error!Response {
        return .{
            .status = st,
            .content_type = "text/html; charset=utf-8",
            .body = try str_mod.String.fromWithAlloc(alloc, content),
            .body_alloc = alloc,
            .header_alloc = alloc,
            .has_alloc = true,
        };
    }

    pub fn jsonWithAlloc(alloc: std.mem.Allocator, st: Status, value: anytype) std.mem.Allocator.Error!Response {
        const encoded = try std.json.Stringify.valueAlloc(alloc, value, .{});
        return .{
            .status = st,
            .content_type = "application/json; charset=utf-8",
            .body = str_mod.String.adoptOwnedSlice(alloc, encoded),
            .body_alloc = alloc,
            .header_alloc = alloc,
            .has_alloc = true,
        };
    }

    pub const text = if (config.is_ambient) struct {
        pub fn text(st: Status, content: []const u8) config.OomResult(Response) {
            return config.unwrapOom(textWithAlloc(runtime.atomicAllocator(), st, content));
        }
    }.text else struct {
        pub fn text(alloc: std.mem.Allocator, st: Status, content: []const u8) config.OomResult(Response) {
            return config.unwrapOom(textWithAlloc(alloc, st, content));
        }
    }.text;

    pub const html = if (config.is_ambient) struct {
        pub fn html(st: Status, content: []const u8) config.OomResult(Response) {
            return config.unwrapOom(htmlWithAlloc(runtime.atomicAllocator(), st, content));
        }
    }.html else struct {
        pub fn html(alloc: std.mem.Allocator, st: Status, content: []const u8) config.OomResult(Response) {
            return config.unwrapOom(htmlWithAlloc(alloc, st, content));
        }
    }.html;

    pub const json = if (!config.enable_json) struct {} else if (config.is_ambient) struct {
        pub fn json(st: Status, value: anytype) config.OomResult(Response) {
            return config.unwrapOom(jsonWithAlloc(runtime.atomicAllocator(), st, value));
        }
    }.json else struct {
        pub fn json(alloc: std.mem.Allocator, st: Status, value: anytype) config.OomResult(Response) {
            return config.unwrapOom(jsonWithAlloc(alloc, st, value));
        }
    }.json;

    pub fn empty(st: Status) Response {
        return .{
            .status = st,
            .content_type = "text/plain; charset=utf-8",
            .body = .empty,
        };
    }
};

pub const Request = struct {
    method: Method,
    target: []const u8,
    path: []const u8,
    query: []const u8,
    headers: []const Header = &.{},
    params: []const Param = &.{},
    body: []const u8 = &.{},
    user_state: ?*anyopaque = null,
    alloc: std.mem.Allocator,

    pub fn param(self: *const Request, name: []const u8) ?[]const u8 {
        for (self.params) |p| {
            if (std.mem.eql(u8, p.key, name)) return p.value;
        }
        return null;
    }

    pub fn header(self: *const Request, name: []const u8) ?[]const u8 {
        for (self.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }

    pub fn queryParam(self: *const Request, name: []const u8) ?[]const u8 {
        if (self.query.len == 0) return null;
        var it = std.mem.splitScalar(u8, self.query, '&');
        while (it.next()) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse {
                if (std.mem.eql(u8, pair, name)) return "";
                continue;
            };
            if (std.mem.eql(u8, pair[0..eq], name)) return pair[eq + 1 ..];
        }
        return null;
    }

    pub fn state(self: *const Request, comptime T: type) *T {
        return @ptrCast(@alignCast(self.user_state.?));
    }

    /// Parses the request body as JSON into `T` using an arena/GC allocator (`runtime.defaultAllocator()` in ambient, `self.alloc` in explicit).
    pub fn json(self: *const Request, comptime T: type) !T {
        if (comptime !config.enable_json) @compileError("Request.json requires -Djson=true");
        return json_mod.parseLeaky(self.alloc, T, self.body);
    }

    pub fn text(self: *const Request, st: Status, content: []const u8) std.mem.Allocator.Error!Response {
        return Response.textWithAlloc(self.alloc, st, content);
    }

    pub fn html(self: *const Request, st: Status, content: []const u8) std.mem.Allocator.Error!Response {
        return Response.htmlWithAlloc(self.alloc, st, content);
    }

    pub fn jsonResp(self: *const Request, st: Status, value: anytype) std.mem.Allocator.Error!Response {
        return Response.jsonWithAlloc(self.alloc, st, value);
    }
};

pub const HandlerSig = fn (req: *Request) anyerror!Response;
pub const Handler = func.Fn(HandlerSig);
pub const HandlerFn = *const HandlerSig;

const Route = struct {
    method: Method,
    pattern: []const u8,
    handler: Handler,
    owned_ctx: bool = false,
};

fn splitTarget(target: []const u8) struct { path: []const u8, query: []const u8 } {
    if (std.mem.indexOfScalar(u8, target, '?')) |q_idx| {
        return .{ .path = target[0..q_idx], .query = target[q_idx + 1 ..] };
    }
    return .{ .path = target, .query = "" };
}

fn matchPattern(
    pattern: []const u8,
    req_path: []const u8,
    params_buf: *[16]Param,
) ?[]const Param {
    var count: usize = 0;
    var pat_it = std.mem.splitScalar(u8, std.mem.trim(u8, pattern, "/"), '/');
    var req_it = std.mem.splitScalar(u8, std.mem.trim(u8, req_path, "/"), '/');

    if (std.mem.eql(u8, std.mem.trim(u8, pattern, "/"), "") and std.mem.eql(u8, std.mem.trim(u8, req_path, "/"), "")) {
        return params_buf[0..0];
    }

    while (true) {
        const p_seg = pat_it.next();
        const r_seg = req_it.next();

        if (p_seg == null and r_seg == null) {
            return params_buf[0..count];
        }
        const ps = p_seg orelse return null;
        if (ps.len > 0 and ps[0] == '*') {
            if (count < params_buf.len) {
                const rest_start = if (req_it.index) |idx| blk: {
                    const prev_seg = r_seg orelse return params_buf[0..count];
                    _ = idx;
                    const trimmed = std.mem.trim(u8, req_path, "/");
                    const offset = @intFromPtr(prev_seg.ptr) - @intFromPtr(trimmed.ptr);
                    break :blk trimmed[offset..];
                } else (r_seg orelse "");
                params_buf[count] = .{ .key = ps[1..], .value = rest_start };
                count += 1;
            }
            return params_buf[0..count];
        }
        const rs = r_seg orelse return null;
        if (ps.len > 0 and ps[0] == ':') {
            if (count < params_buf.len) {
                params_buf[count] = .{ .key = ps[1..], .value = rs };
                count += 1;
            }
        } else if (!std.mem.eql(u8, ps, rs)) {
            return null;
        }
    }
}

/// Flat table-driven data-oriented HTTP router with zero OOP middleware inheritance.
pub const Router = struct {
    explicit_alloc: if (config.is_explicit) std.mem.Allocator else void = if (config.is_explicit) undefined else {},
    routes: std.ArrayList(Route) = .empty,
    user_state: ?*anyopaque = null,

    pub const init = if (config.is_ambient) struct {
        pub fn init() Router {
            return .{};
        }
    }.init else struct {
        pub fn init(alloc: std.mem.Allocator) Router {
            return .{ .explicit_alloc = alloc };
        }
    }.init;

    pub fn withState(self: *Router, ptr: anytype) void {
        self.user_state = @ptrCast(@alignCast(ptr));
    }

    inline fn getAlloc(self: *const Router) std.mem.Allocator {
        return if (comptime config.is_ambient) runtime.defaultAllocator() else self.explicit_alloc;
    }

    pub fn deinit(self: *Router) void {
        if (comptime !config.has_gc) {
            for (self.routes.items) |*r| {
                if (r.owned_ctx) {
                    r.handler.deinitWithAlloc(if (comptime config.is_ambient) null else self.explicit_alloc);
                }
            }
        }
        self.routes.deinit(self.getAlloc());
    }

    fn makeRouteHandler(self: *Router, handler: anytype) std.mem.Allocator.Error!struct { handler: Handler, owned_ctx: bool } {
        const H = @TypeOf(handler);
        if (comptime H == Handler) {
            return .{ .handler = handler, .owned_ctx = false };
        }
        return switch (@typeInfo(H)) {
            .@"fn", .pointer => .{ .handler = Handler.of(handler), .owned_ctx = false },
            .@"struct" => blk: {
                if (comptime !func.traits.isCallableStruct(H)) {
                    @compileError("Router handler struct must declare `call` or `pub fn _`");
                }
                if (comptime @sizeOf(H) == 0) {
                    const Adapter = struct {
                        fn invoke(req: *Request) anyerror!Response {
                            const h: H = .{};
                            return func.traits.call1(h, req);
                        }
                    };
                    break :blk .{ .handler = Handler.of(Adapter.invoke), .owned_ctx = false };
                }
                const alloc = if (comptime config.is_ambient) mem.allocFor(H) else self.explicit_alloc;
                const wrapped = try Handler.fromWithAlloc(alloc, handler);
                break :blk .{ .handler = wrapped, .owned_ctx = true };
            },
            else => @compileError("Unsupported Router handler type: " ++ @typeName(H)),
        };
    }

    pub fn routeFallible(self: *Router, method: Method, pattern: []const u8, handler: anytype) std.mem.Allocator.Error!void {
        const entry = try self.makeRouteHandler(handler);
        try self.routes.append(self.getAlloc(), .{
            .method = method,
            .pattern = pattern,
            .handler = entry.handler,
            .owned_ctx = entry.owned_ctx,
        });
    }

    pub fn route(self: *Router, method: Method, pattern: []const u8, handler: anytype) config.OomResult(void) {
        return config.unwrapOom(self.routeFallible(method, pattern, handler));
    }

    pub fn get(self: *Router, pattern: []const u8, handler: anytype) config.OomResult(void) {
        return self.route(.GET, pattern, handler);
    }

    pub fn post(self: *Router, pattern: []const u8, handler: anytype) config.OomResult(void) {
        return self.route(.POST, pattern, handler);
    }

    pub fn put(self: *Router, pattern: []const u8, handler: anytype) config.OomResult(void) {
        return self.route(.PUT, pattern, handler);
    }

    pub fn delete(self: *Router, pattern: []const u8, handler: anytype) config.OomResult(void) {
        return self.route(.DELETE, pattern, handler);
    }

    pub fn dispatch(
        self: *const Router,
        alloc: std.mem.Allocator,
        method: Method,
        target: []const u8,
        headers: []const Header,
        body: []const u8,
    ) Response {
        const parts = splitTarget(target);
        var params_buf: [16]Param = undefined;
        var path_matched = false;

        for (self.routes.items) |r| {
            const matched = matchPattern(r.pattern, parts.path, &params_buf) orelse continue;
            path_matched = true;
            if (r.method != method) continue;

            var req: Request = .{
                .method = method,
                .target = target,
                .path = parts.path,
                .query = parts.query,
                .headers = headers,
                .params = matched,
                .body = body,
                .user_state = self.user_state,
                .alloc = alloc,
            };

            if (comptime config.enable_errors) errors.clearError();
            return r.handler.call(&req) catch |err| {
                const diag = if (comptime config.enable_errors) errors.lastError() else null;
                var msg_owned: ?[]u8 = null;
                defer if (msg_owned) |m| alloc.free(m);
                const msg: []const u8 = if (diag) |d| blk: {
                    if (std.fmt.allocPrint(alloc, "Internal Server Error ({s}): {s}", .{ @errorName(err), d })) |s| {
                        msg_owned = s;
                        break :blk s;
                    } else |_| break :blk @errorName(err);
                } else @errorName(err);
                return Response.textWithAlloc(alloc, .internal_server_error, msg) catch Response.empty(.internal_server_error);
            };
        }

        if (path_matched) {
            return Response.textWithAlloc(alloc, .method_not_allowed, "Method Not Allowed") catch Response.empty(.method_not_allowed);
        }
        return Response.textWithAlloc(alloc, .not_found, "Not Found") catch Response.empty(.not_found);
    }
};
