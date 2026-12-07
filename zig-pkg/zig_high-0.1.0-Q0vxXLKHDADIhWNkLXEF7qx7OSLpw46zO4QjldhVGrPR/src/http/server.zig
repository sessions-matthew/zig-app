//! Concurrent HTTP/1.1 server powered by Zig 0.17 `std.Io.net` & `std.http.Server`
//! with automatic Boehm GC worker-thread registration and per-request arena cleanup.

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const router_mod = @import("router.zig");

pub const Server = struct {
    explicit_alloc: if (config.is_explicit) std.mem.Allocator else void = if (config.is_explicit) undefined else {},
    explicit_io: if (config.is_explicit) std.Io else void = if (config.is_explicit) undefined else {},
    net_server: std.Io.net.Server,
    router: *const router_mod.Router,

    fn listenImpl(
        alloc: std.mem.Allocator,
        io: std.Io,
        host: []const u8,
        port_num: u16,
        r: *const router_mod.Router,
    ) !Server {
        const addr = std.Io.net.IpAddress.parse(host, port_num) catch try std.Io.net.IpAddress.resolve(io, host, port_num);
        const net_srv = try addr.listen(io, .{ .reuse_address = true });
        return .{
            .explicit_alloc = if (comptime config.is_explicit) alloc else {},
            .explicit_io = if (comptime config.is_explicit) io else {},
            .net_server = net_srv,
            .router = r,
        };
    }

    pub const listen = if (config.is_ambient) struct {
        pub fn listen(host: []const u8, port_num: u16, r: *const router_mod.Router) !Server {
            return listenImpl(runtime.defaultAllocator(), runtime.defaultIo(), host, port_num, r);
        }
    }.listen else struct {
        pub fn listen(alloc: std.mem.Allocator, io: std.Io, host: []const u8, port_num: u16, r: *const router_mod.Router) !Server {
            return listenImpl(alloc, io, host, port_num, r);
        }
    }.listen;

    inline fn getAlloc(self: *const Server) std.mem.Allocator {
        return if (comptime config.is_ambient) runtime.defaultAllocator() else self.explicit_alloc;
    }

    inline fn getIo(self: *const Server) std.Io {
        return if (comptime config.is_ambient) runtime.defaultIo() else self.explicit_io;
    }

    pub fn port(self: *const Server) u16 {
        return self.net_server.socket.address.getPort();
    }

    pub fn deinit(self: *Server) void {
        self.net_server.deinit(self.getIo());
    }

    fn handleConnection(self: *const Server, stream: std.Io.net.Stream) void {
        runtime.onThreadEnter();
        const io = self.getIo();
        const backing_alloc = self.getAlloc();
        defer stream.close(io);

        var read_buf: [8192]u8 = undefined;
        var write_buf: [4096]u8 = undefined;
        var stream_reader = stream.reader(io, &read_buf);
        var stream_writer = stream.writer(io, &write_buf);
        var http_server = std.http.Server.init(&stream_reader.interface, &stream_writer.interface);

        while (true) {
            var http_req = http_server.receiveHead() catch |err| switch (err) {
                error.HttpConnectionClosing => return,
                else => return,
            };

            var req_arena = std.heap.ArenaAllocator.init(backing_alloc);
            defer req_arena.deinit();
            const arena = req_arena.allocator();

            // Copy target & headers BEFORE readerExpectContinue invalidates `head` slices.
            const target_copy = arena.dupe(u8, http_req.head.target) catch return;
            var hdrs: std.ArrayList(router_mod.Header) = .empty;
            var hit = http_req.iterateHeaders();
            while (hit.next()) |h| {
                const name_c = arena.dupe(u8, h.name) catch return;
                const val_c = arena.dupe(u8, h.value) catch return;
                hdrs.append(arena, .{ .name = name_c, .value = val_c }) catch return;
            }

            var body_transfer: [4096]u8 = undefined;
            const body_reader = http_req.readerExpectContinue(&body_transfer) catch return;
            const body_bytes = body_reader.allocRemaining(arena, .limited(4 * 1024 * 1024)) catch return;

            var resp = self.router.dispatch(
                arena,
                http_req.head.method,
                target_copy,
                hdrs.items,
                body_bytes,
            );
            defer resp.deinit();

            var resp_hdrs: std.ArrayList(router_mod.Header) = .empty;
            resp_hdrs.append(arena, .{ .name = "content-type", .value = resp.content_type }) catch return;
            for (resp.headers.items) |h| {
                resp_hdrs.append(arena, h) catch return;
            }

            const keep_alive = http_req.head.keep_alive;
            http_req.respond(resp.body.bytes(), .{
                .status = resp.status,
                .keep_alive = keep_alive,
                .extra_headers = resp_hdrs.items,
            }) catch return;

            if (!keep_alive) return;
        }
    }

    /// Accepts and serves a single HTTP connection (supports keep-alive requests on that socket).
    pub fn serveOne(self: *Server) !void {
        const stream = try self.net_server.accept(self.getIo());
        self.handleConnection(stream);
    }

    /// Serves incoming connections concurrently via `std.Io.Group` (`max_connections == null` runs indefinitely).
    pub fn serve(self: *Server, max_connections: ?usize) !void {
        const io = self.getIo();
        var group: std.Io.Group = .init;
        defer group.await(io) catch {};

        var served: usize = 0;
        while (max_connections == null or served < max_connections.?) : (served += 1) {
            const stream = try self.net_server.accept(io);
            try group.concurrent(io, handleConnection, .{ self, stream });
        }
    }
};
