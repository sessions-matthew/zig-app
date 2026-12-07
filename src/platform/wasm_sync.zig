//! Non-Blocking TCP Live Hot-Reload Receiver & Client (`src/platform/wasm_sync.zig`).
//!
//! Listens on port `4949` (`wasm_protocol.DEFAULT_SYNC_PORT`) or connects outbound when
//! `LIGHTNING_WASM_HOST` is set so desktop/mobile hosts receive freshly compiled `.wasm`
//! builds over USB (`iproxy 4949 4949`) or local Wi-Fi without restarting the app:
//!
//! Wire Protocols (little-endian framing on the same TCP stream):
//!   1. Full-App Guest Hot-Reload:
//!      `"ZWHM" (4B) || payload_len (u32 LE) || wasm_bytes`
//!      Writes atomically to `app_wasm_dest_path` (if configured) and/or reloads `HotWasm`.
//!   2. Editor Plugin Hot-Reload / Install:
//!      `"ZWPL" (4B) || name_len (u16 LE) || name_utf8 || payload_len (u32 LE) || wasm_bytes`
//!      Sanitizes filename (`<plugins_dir>/<stem>.wasm`) and writes atomically to disk so
//!      `PluginManager` picks it up immediately.

const std = @import("std");
const builtin = @import("builtin");
const app_api = @import("app_api.zig");
const bundle = @import("bundle.zig");
const fs_util = @import("fs_util.zig");
const hot_wasm = @import("hot_wasm.zig");
const wp = @import("wasm_protocol.zig");

const is_windows = (builtin.os.tag == .windows);
const is_wasm = builtin.cpu.arch.isWasm();
const is_linux = (builtin.os.tag == .linux);
const is_darwin = (builtin.os.tag == .macos or builtin.os.tag == .ios);

pub const DEFAULT_PORT: u16 = wp.DEFAULT_SYNC_PORT;

pub const PollResult = struct {
    app_reloaded: bool = false,
    plugin_updated: bool = false,
    deinit_native: bool = false,
};

/// Shared mobile Wasm runtime coordinator for iOS and Android hosts:
/// initializes `HotWasm`, discovers `<DocumentsRoot>/lightning_guest.wasm` or
/// `<AssetsRoot>/wasm/lightning_guest.wasm`, runs TCP sync (`LIGHTNING_WASM_HOST`
/// client mode or port 4949 server), and supports live native -> Wasm handoff.
pub const MobileWasmRuntime = struct {
    hot: hot_wasm.HotWasm,
    sync: WasmSyncServer,
    docs_wasm_buf: [512:0]u8 = @splat(0),
    docs_wasm_len: usize = 0,
    assets_wasm_buf: [512:0]u8 = @splat(0),
    assets_wasm_len: usize = 0,
    native_only: bool = false,
    use_wasm: bool = false,
    native_app_initialized: bool = false,

    pub fn init(allocator: std.mem.Allocator, workspace_root: []const u8) MobileWasmRuntime {
        const docs_root = std.mem.trimEnd(u8, bundle.getDocumentsRoot(), "/");
        const assets_root = std.mem.trimEnd(u8, bundle.getAssetsRoot(), "/");

        var docs_z: [512:0]u8 = @splat(0);
        if (std.fmt.bufPrint(docs_z[0 .. docs_z.len - 1], "{s}", .{docs_root})) |ds| {
            docs_z[ds.len] = 0;
            _ = fs_util.mkdir(docs_z[0..ds.len :0].ptr, 0o755);
        } else |_| {}

        var plugins_dir_buf: [512:0]u8 = @splat(0);
        const plugins_dir = std.fmt.bufPrint(plugins_dir_buf[0 .. plugins_dir_buf.len - 1], "{s}/plugins", .{docs_root}) catch "";
        if (plugins_dir.len > 0) {
            plugins_dir_buf[plugins_dir.len] = 0;
            _ = fs_util.mkdir(plugins_dir_buf[0..plugins_dir.len :0].ptr, 0o755);
        }

        const wasm_host_opt: ?[]const u8 = if (fs_util.getenv("LIGHTNING_WASM_HOST")) |hz| blk: {
            const s = std.mem.span(hz);
            break :blk if (s.len > 0) s else null;
        } else null;

        const native_only = if (fs_util.getenv("LIGHTNING_NATIVE_ONLY")) |nz|
            std.mem.eql(u8, std.mem.span(nz), "1")
        else
            false;

        var rt = MobileWasmRuntime{
            .hot = hot_wasm.HotWasm.init(allocator, workspace_root),
            .sync = undefined,
            .native_only = native_only,
        };

        const docs_wasm = std.fmt.bufPrint(rt.docs_wasm_buf[0 .. rt.docs_wasm_buf.len - 1], "{s}/lightning_guest.wasm", .{docs_root}) catch "";
        rt.docs_wasm_buf[docs_wasm.len] = 0;
        rt.docs_wasm_len = docs_wasm.len;

        const assets_wasm = if (assets_root.len > 0)
            (std.fmt.bufPrint(rt.assets_wasm_buf[0 .. rt.assets_wasm_buf.len - 1], "{s}/wasm/lightning_guest.wasm", .{assets_root}) catch "")
        else
            "";
        rt.assets_wasm_buf[assets_wasm.len] = 0;
        rt.assets_wasm_len = assets_wasm.len;

        rt.sync = if (wasm_host_opt) |wh|
            WasmSyncServer.initClient(allocator, wh, DEFAULT_PORT, docs_wasm, plugins_dir)
        else
            WasmSyncServer.init(allocator, DEFAULT_PORT, docs_wasm, plugins_dir);

        return rt;
    }

    /// Loads any bundled or synced `lightning_guest.wasm` in-place once `self` is at its stable address.
    pub fn loadInitial(self: *MobileWasmRuntime, ctx: *app_api.PlatformContext) void {
        if (self.native_only) return;
        if (self.docs_wasm_len > 0) {
            const dp: [*:0]const u8 = self.docs_wasm_buf[0..self.docs_wasm_len :0].ptr;
            if (fs_util.statMtimeHash(dp) != 0) {
                if (self.hot.loadFromFile(dp, ctx)) |_| {
                    self.use_wasm = true;
                    return;
                } else |_| {}
            }
        }
        if (self.assets_wasm_len > 0) {
            const ap: [*:0]const u8 = self.assets_wasm_buf[0..self.assets_wasm_len :0].ptr;
            if (fs_util.statMtimeHash(ap) != 0) {
                if (self.hot.loadFromFile(ap, ctx)) |_| {
                    self.use_wasm = true;
                } else |_| {}
            }
        }
    }

    pub fn pollAndCheckReload(self: *MobileWasmRuntime, ctx: *app_api.PlatformContext) PollResult {
        var res = self.sync.poll(&self.hot, ctx);
        if (res.app_reloaded and !self.use_wasm) {
            res.deinit_native = self.native_app_initialized;
            self.native_app_initialized = false;
            self.use_wasm = true;
        } else if (self.use_wasm) {
            if (self.hot.checkAndReload(ctx)) {
                res.app_reloaded = true;
            }
        }
        return res;
    }

    pub fn deinit(self: *MobileWasmRuntime) void {
        self.sync.deinit();
        self.hot.deinit();
    }
};

const net_c = if (!is_windows and !is_wasm) struct {
    pub const AF_INET: c_int = 2;
    pub const SOCK_STREAM: c_int = 1;
    pub const SOL_SOCKET: c_int = if (is_linux) 1 else 0xffff;
    pub const SO_REUSEADDR: c_int = if (is_linux) 2 else 0x0004;
    pub const SO_NOSIGPIPE: c_int = 0x1022;
    pub const F_GETFL: c_int = 3;
    pub const F_SETFL: c_int = 4;
    pub const O_NONBLOCK: c_int = if (is_linux) 0x0800 else 0x0004;

    pub const sockaddr_in = if (is_linux) extern struct {
        sin_family: u16 = AF_INET,
        sin_port: u16 = 0,
        sin_addr: u32 = 0,
        sin_zero: [8]u8 = @splat(0),
    } else extern struct {
        sin_len: u8 = @sizeOf(sockaddr_in),
        sin_family: u8 = AF_INET,
        sin_port: u16 = 0,
        sin_addr: u32 = 0,
        sin_zero: [8]u8 = @splat(0),
    };

    extern "c" fn socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
    extern "c" fn setsockopt(sockfd: c_int, level: c_int, optname: c_int, optval: *const anyopaque, optlen: u32) c_int;
    extern "c" fn bind(sockfd: c_int, addr: *const sockaddr_in, addrlen: u32) c_int;
    extern "c" fn listen(sockfd: c_int, backlog: c_int) c_int;
    extern "c" fn accept(sockfd: c_int, addr: ?*anyopaque, addrlen: ?*u32) c_int;
    extern "c" fn connect(sockfd: c_int, addr: *const sockaddr_in, addrlen: u32) c_int;
    extern "c" fn getsockname(sockfd: c_int, addr: *sockaddr_in, addrlen: *u32) c_int;
    extern "c" fn inet_addr(cp: [*:0]const u8) u32;
    extern "c" fn time(tloc: ?*i64) i64;
    extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
    extern "c" fn recv(sockfd: c_int, buf: [*]u8, len: usize, flags: c_int) isize;
    extern "c" fn send(sockfd: c_int, buf: [*]const u8, len: usize, flags: c_int) isize;
    extern "c" fn close(fd: c_int) c_int;
} else struct {};

fn setNonBlockingAndNoSigpipe(fd: c_int) void {
    if (comptime (is_windows or is_wasm)) return;
    if (comptime is_darwin) {
        const one: c_int = 1;
        _ = net_c.setsockopt(fd, net_c.SOL_SOCKET, net_c.SO_NOSIGPIPE, &one, @sizeOf(c_int));
    }
    const flags = net_c.fcntl(fd, net_c.F_GETFL, @as(c_int, 0));
    if (flags >= 0) {
        _ = net_c.fcntl(fd, net_c.F_SETFL, flags | net_c.O_NONBLOCK);
    }
}

const ParseStage = enum(u8) {
    magic = 0,
    zwhm_len,
    zwpl_name_len,
    zwpl_name,
    zwpl_wasm_len,
    payload,
};

pub const WasmSyncServer = struct {
    allocator: std.mem.Allocator,
    is_client: bool = false,
    remote_addr_be: u32 = 0,
    remote_port: u16 = 0,
    last_connect_s: i64 = 0,
    listen_fd: c_int = -1,
    client_fd: c_int = -1,

    app_dest_buf: [512:0]u8 = @splat(0),
    app_dest_len: usize = 0,
    plugins_dir_buf: [512:0]u8 = @splat(0),
    plugins_dir_len: usize = 0,
    last_plugin_buf: [128]u8 = @splat(0),
    last_plugin_len: usize = 0,

    stage: ParseStage = .magic,
    hdr_buf: [4]u8 = @splat(0),
    hdr_len: usize = 0,
    is_plugin_pkt: bool = false,
    plugin_name_len: u16 = 0,
    plugin_name_buf: [128]u8 = @splat(0),
    expected_len: u32 = 0,
    payload_buf: std.ArrayListUnmanaged(u8) = .empty,

    pub fn init(
        allocator: std.mem.Allocator,
        port: u16,
        app_wasm_dest_path: []const u8,
        plugins_dir_path: []const u8,
    ) WasmSyncServer {
        var srv = WasmSyncServer{ .allocator = allocator };
        srv.setPaths(app_wasm_dest_path, plugins_dir_path);

        if (comptime (is_windows or is_wasm)) return srv else {
            const fd = net_c.socket(net_c.AF_INET, net_c.SOCK_STREAM, 0);
            if (fd < 0) return srv;

            const yes: c_int = 1;
            _ = net_c.setsockopt(fd, net_c.SOL_SOCKET, net_c.SO_REUSEADDR, &yes, @sizeOf(c_int));

            var addr = net_c.sockaddr_in{
                .sin_port = std.mem.nativeToBig(u16, port),
                .sin_addr = 0,
            };
            if (net_c.bind(fd, &addr, @sizeOf(net_c.sockaddr_in)) < 0) {
                _ = net_c.close(fd);
                return srv;
            }
            if (net_c.listen(fd, 4) < 0) {
                _ = net_c.close(fd);
                return srv;
            }
            setNonBlockingAndNoSigpipe(fd);
            srv.listen_fd = fd;

            const bound_port = srv.ephemeralBoundPort();
            var log_buf: [96]u8 = undefined;
            const msg = std.fmt.bufPrint(&log_buf, "[wasm-sync] Listening for hot-reload .wasm on port {d}\n", .{bound_port}) catch "";
            if (msg.len > 0) _ = fs_util.writeAllRaw(2, msg);
            return srv;
        }
    }

    pub fn initClient(
        allocator: std.mem.Allocator,
        host: []const u8,
        port: u16,
        app_wasm_dest_path: []const u8,
        plugins_dir_path: []const u8,
    ) WasmSyncServer {
        var srv = WasmSyncServer{
            .allocator = allocator,
            .is_client = true,
            .remote_port = port,
        };
        srv.setPaths(app_wasm_dest_path, plugins_dir_path);
        if (comptime (is_windows or is_wasm)) return srv else {
            var host_z: [64]u8 = @splat(0);
            const n = @min(host.len, host_z.len - 1);
            @memcpy(host_z[0..n], host[0..n]);
            srv.remote_addr_be = net_c.inet_addr(@ptrCast(&host_z));
            return srv;
        }
    }

    pub fn setPaths(self: *WasmSyncServer, app_wasm_dest_path: []const u8, plugins_dir_path: []const u8) void {
        const an = @min(app_wasm_dest_path.len, self.app_dest_buf.len - 1);
        if (an > 0) @memcpy(self.app_dest_buf[0..an], app_wasm_dest_path[0..an]);
        self.app_dest_buf[an] = 0;
        self.app_dest_len = an;

        const pn = @min(plugins_dir_path.len, self.plugins_dir_buf.len - 1);
        if (pn > 0) @memcpy(self.plugins_dir_buf[0..pn], plugins_dir_path[0..pn]);
        self.plugins_dir_buf[pn] = 0;
        self.plugins_dir_len = pn;
    }

    pub fn ephemeralBoundPort(self: *const WasmSyncServer) u16 {
        if (comptime (is_windows or is_wasm)) return 0 else {
            if (self.listen_fd < 0) return 0;
            var addr: net_c.sockaddr_in = .{};
            var len: u32 = @sizeOf(net_c.sockaddr_in);
            if (net_c.getsockname(self.listen_fd, &addr, &len) != 0) return 0;
            return std.mem.bigToNative(u16, addr.sin_port);
        }
    }

    pub fn appDestPath(self: *const WasmSyncServer) []const u8 {
        return self.app_dest_buf[0..self.app_dest_len];
    }

    pub fn pluginsDir(self: *const WasmSyncServer) []const u8 {
        return self.plugins_dir_buf[0..self.plugins_dir_len];
    }

    pub fn deinit(self: *WasmSyncServer) void {
        if (comptime (!is_windows and !is_wasm)) {
            if (self.client_fd >= 0) {
                _ = net_c.close(self.client_fd);
                self.client_fd = -1;
            }
            if (self.listen_fd >= 0) {
                _ = net_c.close(self.listen_fd);
                self.listen_fd = -1;
            }
        }
        self.payload_buf.deinit(self.allocator);
    }

    fn resetPacket(self: *WasmSyncServer) void {
        self.stage = .magic;
        self.hdr_len = 0;
        self.is_plugin_pkt = false;
        self.plugin_name_len = 0;
        self.expected_len = 0;
        self.payload_buf.clearRetainingCapacity();
    }

    fn resetClient(self: *WasmSyncServer) void {
        if (comptime (!is_windows and !is_wasm)) {
            if (self.client_fd >= 0) {
                _ = net_c.close(self.client_fd);
                self.client_fd = -1;
            }
        }
        self.resetPacket();
    }

    fn sendReply(fd: c_int, ok: bool, msg: []const u8) void {
        if (comptime (is_windows or is_wasm)) return else {
            var hdr: [3]u8 = undefined;
            hdr[0] = if (ok) 0 else 1;
            const mlen: u16 = @intCast(@min(msg.len, 1024));
            std.mem.writeInt(u16, hdr[1..3], mlen, .little);
            _ = net_c.send(fd, &hdr, 3, 0);
            if (mlen > 0) _ = net_c.send(fd, msg.ptr, mlen, 0);
        }
    }

    fn readExactStep(fd: c_int, dst: []u8, pos: *usize) enum { need_more, done, closed } {
        if (comptime (is_windows or is_wasm)) return .closed else {
            while (pos.* < dst.len) {
                const n = net_c.recv(fd, dst[pos.*..].ptr, dst.len - pos.*, 0);
                if (n < 0) return .need_more;
                if (n == 0) return .closed;
                pos.* += @intCast(n);
            }
            return .done;
        }
    }

    fn sanitizePluginFilename(raw_name: []const u8, out: *[128]u8) ?[]const u8 {
        const base = std.fs.path.basename(raw_name);
        if (base.len == 0 or base.len >= 120) return null;
        var pos: usize = 0;
        for (base) |ch| {
            const valid = (ch >= 'a' and ch <= 'z') or
                (ch >= 'A' and ch <= 'Z') or
                (ch >= '0' and ch <= '9') or
                ch == '_' or ch == '-' or ch == '.';
            if (!valid) return null;
            out[pos] = ch;
            pos += 1;
        }
        if (pos == 0 or std.mem.eql(u8, out[0..pos], ".") or std.mem.eql(u8, out[0..pos], "..")) return null;
        if (!std.mem.endsWith(u8, out[0..pos], ".wasm")) {
            if (pos + 5 >= out.len) return null;
            @memcpy(out[pos .. pos + 5], ".wasm");
            pos += 5;
        }
        return out[0..pos];
    }

    pub fn poll(
        self: *WasmSyncServer,
        hot: ?*hot_wasm.HotWasm,
        ctx: ?*app_api.PlatformContext,
    ) PollResult {
        var res = PollResult{};
        if (comptime (is_windows or is_wasm)) return res else {
            if (self.is_client) {
                if (self.client_fd < 0) {
                    const now_s = net_c.time(null);
                    if (now_s - self.last_connect_s < 2) return res;
                    self.last_connect_s = now_s;
                    const fd = net_c.socket(net_c.AF_INET, net_c.SOCK_STREAM, 0);
                    if (fd < 0) return res;
                    setNonBlockingAndNoSigpipe(fd);
                    var addr = net_c.sockaddr_in{
                        .sin_port = std.mem.nativeToBig(u16, self.remote_port),
                        .sin_addr = self.remote_addr_be,
                    };
                    _ = net_c.connect(fd, &addr, @sizeOf(net_c.sockaddr_in));
                    self.client_fd = fd;
                    self.resetPacket();
                }
            } else {
                if (self.listen_fd < 0) return res;
                if (self.client_fd < 0) {
                    const cfd = net_c.accept(self.listen_fd, null, null);
                    if (cfd < 0) return res;
                    setNonBlockingAndNoSigpipe(cfd);
                    self.client_fd = cfd;
                    self.resetPacket();
                }
            }

            var packets_handled: usize = 0;
            while (packets_handled < 8) : (packets_handled += 1) {
                if (self.stage == .magic) {
                    switch (readExactStep(self.client_fd, &self.hdr_buf, &self.hdr_len)) {
                        .need_more => return res,
                        .closed => {
                            self.resetClient();
                            return res;
                        },
                        .done => {
                            if (std.mem.eql(u8, &self.hdr_buf, &wp.MAGIC_APP_WASM)) {
                                self.is_plugin_pkt = false;
                                self.hdr_len = 0;
                                self.stage = .zwhm_len;
                            } else if (std.mem.eql(u8, &self.hdr_buf, &wp.MAGIC_PLUGIN_WASM)) {
                                self.is_plugin_pkt = true;
                                self.hdr_len = 0;
                                self.stage = .zwpl_name_len;
                            } else {
                                sendReply(self.client_fd, false, "invalid magic");
                                self.resetClient();
                                return res;
                            }
                        },
                    }
                }

                if (self.stage == .zwhm_len or self.stage == .zwpl_wasm_len) {
                    switch (readExactStep(self.client_fd, &self.hdr_buf, &self.hdr_len)) {
                        .need_more => return res,
                        .closed => {
                            self.resetClient();
                            return res;
                        },
                        .done => {
                            const plen = std.mem.readInt(u32, &self.hdr_buf, .little);
                            if (plen == 0 or plen > wp.MAX_SYNC_PAYLOAD_BYTES) {
                                sendReply(self.client_fd, false, "invalid payload size");
                                self.resetClient();
                                return res;
                            }
                            self.expected_len = plen;
                            self.payload_buf.ensureTotalCapacity(self.allocator, plen) catch {
                                sendReply(self.client_fd, false, "oom");
                                self.resetClient();
                                return res;
                            };
                            self.stage = .payload;
                        },
                    }
                }

                if (self.stage == .zwpl_name_len) {
                    switch (readExactStep(self.client_fd, self.hdr_buf[0..2], &self.hdr_len)) {
                        .need_more => return res,
                        .closed => {
                            self.resetClient();
                            return res;
                        },
                        .done => {
                            const nlen = std.mem.readInt(u16, self.hdr_buf[0..2], .little);
                            if (nlen == 0 or nlen >= self.plugin_name_buf.len) {
                                sendReply(self.client_fd, false, "invalid plugin name length");
                                self.resetClient();
                                return res;
                            }
                            self.plugin_name_len = nlen;
                            self.hdr_len = 0;
                            self.stage = .zwpl_name;
                        },
                    }
                }

                if (self.stage == .zwpl_name) {
                    switch (readExactStep(self.client_fd, self.plugin_name_buf[0..self.plugin_name_len], &self.hdr_len)) {
                        .need_more => return res,
                        .closed => {
                            self.resetClient();
                            return res;
                        },
                        .done => {
                            self.hdr_len = 0;
                            self.stage = .zwpl_wasm_len;
                        },
                    }
                }

                if (self.stage == .zwpl_wasm_len) {
                    switch (readExactStep(self.client_fd, &self.hdr_buf, &self.hdr_len)) {
                        .need_more => return res,
                        .closed => {
                            self.resetClient();
                            return res;
                        },
                        .done => {
                            const plen = std.mem.readInt(u32, &self.hdr_buf, .little);
                            if (plen == 0 or plen > wp.MAX_SYNC_PAYLOAD_BYTES) {
                                sendReply(self.client_fd, false, "invalid payload size");
                                self.resetClient();
                                return res;
                            }
                            self.expected_len = plen;
                            self.payload_buf.ensureTotalCapacity(self.allocator, plen) catch {
                                sendReply(self.client_fd, false, "oom");
                                self.resetClient();
                                return res;
                            };
                            self.stage = .payload;
                        },
                    }
                }

                if (self.stage == .payload) {
                    var tmp: [8192]u8 = undefined;
                    while (self.payload_buf.items.len < self.expected_len) {
                        const rem = self.expected_len - @as(u32, @intCast(self.payload_buf.items.len));
                        const to_read: usize = @min(rem, tmp.len);
                        const n = net_c.recv(self.client_fd, &tmp, to_read, 0);
                        if (n < 0) return res;
                        if (n == 0) {
                            self.resetClient();
                            return res;
                        }
                        self.payload_buf.appendSlice(self.allocator, tmp[0..@intCast(n)]) catch {
                            sendReply(self.client_fd, false, "oom");
                            self.resetClient();
                            return res;
                        };
                    }

                    if (!self.is_plugin_pkt) {
                        if (self.app_dest_len > 0) {
                            if (!fs_util.writeSliceToDiskAtomic(&self.app_dest_buf, self.payload_buf.items)) {
                                sendReply(self.client_fd, false, "disk write failed");
                                self.resetPacket();
                                return res;
                            }
                        }
                        if (hot) |hw| {
                            if (ctx) |pctx| {
                                hw.loadFromBytes(self.payload_buf.items, pctx) catch |err| {
                                    const emsg = if (hw.lastErrorSlice().len > 0) hw.lastErrorSlice() else @errorName(err);
                                    sendReply(self.client_fd, false, emsg);
                                    self.resetPacket();
                                    return res;
                                };
                                res.app_reloaded = true;
                            }
                        } else if (self.app_dest_len > 0) {
                            res.app_reloaded = true;
                        }
                        sendReply(self.client_fd, true, "ok");
                    } else {
                        var safe_buf: [128]u8 = undefined;
                        const safe_name = sanitizePluginFilename(self.plugin_name_buf[0..self.plugin_name_len], &safe_buf) orelse {
                            sendReply(self.client_fd, false, "invalid plugin filename");
                            self.resetPacket();
                            return res;
                        };
                        if (self.plugins_dir_len == 0) {
                            sendReply(self.client_fd, false, "no plugin dir");
                            self.resetPacket();
                            return res;
                        }
                        _ = fs_util.mkdir(&self.plugins_dir_buf, 0o755);
                        var dest_buf: [768:0]u8 = @splat(0);
                        const dest_path = std.fmt.bufPrint(dest_buf[0 .. dest_buf.len - 1], "{s}/{s}", .{ self.pluginsDir(), safe_name }) catch {
                            sendReply(self.client_fd, false, "path too long");
                            self.resetPacket();
                            return res;
                        };
                        dest_buf[dest_path.len] = 0;
                        if (!fs_util.writeSliceToDiskAtomic(dest_buf[0..dest_path.len :0].ptr, self.payload_buf.items)) {
                            sendReply(self.client_fd, false, "plugin write failed");
                            self.resetPacket();
                            return res;
                        }
                        @memcpy(self.last_plugin_buf[0..safe_name.len], safe_name);
                        self.last_plugin_len = safe_name.len;
                        res.plugin_updated = true;
                        sendReply(self.client_fd, true, "ok");
                    }

                    self.resetPacket();
                }
            }
            return res;
        }
    }
};

test "WasmSyncServer: sanitizePluginFilename guards traversal and appends .wasm" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("doc_metrics.wasm", WasmSyncServer.sanitizePluginFilename("zig-out/wasm-plugins/doc_metrics", &buf).?);
    try std.testing.expectEqualStrings("zig_lsp.wasm", WasmSyncServer.sanitizePluginFilename("zig_lsp.wasm", &buf).?);
    try std.testing.expect(WasmSyncServer.sanitizePluginFilename("../..", &buf) == null);
    try std.testing.expect(WasmSyncServer.sanitizePluginFilename("bad$name", &buf) == null);
}
