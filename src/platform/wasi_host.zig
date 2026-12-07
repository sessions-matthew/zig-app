//! Sandboxed `wasi_snapshot_preview1` Host Implementation (`src/platform/wasi_host.zig`).
//!
//! Shared by both `HotWasm` (full-app Wasm hot-reloading) and `WasmPluginInstance`
//! (mobile `.wasm` plugins) so standard `wasm32-wasi` libc I/O (`fopen`, `fread`, `fwrite`,
//! `stat`, `opendir`/`readdir`, `mkdir`, `unlink`, `rename`, clock & random entropy) works
//! uniformly across macOS, iOS, Android, Linux, and Windows.

const std = @import("std");
const builtin = @import("builtin");
const wasm_vm = @import("wasm_vm.zig");
const fs_util = @import("fs_util.zig");

const c_stdio = struct {
    pub const FILE = opaque {};
    pub const SEEK_SET: c_int = 0;
    pub const SEEK_CUR: c_int = 1;
    pub const SEEK_END: c_int = 2;
    extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) callconv(.c) ?*FILE;
    extern "c" fn fclose(stream: *FILE) callconv(.c) c_int;
    extern "c" fn fread(ptr: [*]u8, size: usize, nmemb: usize, stream: *FILE) callconv(.c) usize;
    extern "c" fn fwrite(ptr: [*]const u8, size: usize, nmemb: usize, stream: *FILE) callconv(.c) usize;
    extern "c" fn fseek(stream: *FILE, offset: c_long, whence: c_int) callconv(.c) c_int;
    extern "c" fn ftell(stream: *FILE) callconv(.c) c_long;
};

const wasi = std.os.wasi;
const WasmInstance = wasm_vm.WasmInstance;
const WasmError = wasm_vm.WasmError;
const Value = wasm_vm.Value;

pub const MaxOpenFds: usize = 64;
const BaseDynamicFd: i32 = 5;

const FdKind = enum(u8) {
    empty = 0,
    stdin,
    stdout,
    stderr,
    preopen_dir,
    file,
    dir,
};

const FdEntry = struct {
    kind: FdKind = .empty,
    fp: ?*c_stdio.FILE = null,
    dirp: ?*fs_util.DIR = null,
    is_append: bool = false,
    dir_cookie: u64 = 0,
    path_len: u16 = 0,
    path_buf: [512:0]u8 = @splat(0),
};

pub const WasiHost = struct {
    root_dir_buf: [512]u8 = @splat(0),
    root_dir_len: usize = 0,
    secondary_ro_buf: [512]u8 = @splat(0),
    secondary_ro_len: usize = 0,
    sandbox_strict: bool = true,
    prng: std.Random.DefaultPrng = std.Random.DefaultPrng.init(0x9E37_79B9_7F4A_7C15),
    fds: [MaxOpenFds]FdEntry = @splat(.{}),

    pub fn init(root_dir: []const u8, sandbox_strict: bool) WasiHost {
        var self = WasiHost{
            .sandbox_strict = sandbox_strict,
        };
        self.setRootDir(root_dir);
        self.resetFds();
        return self;
    }

    pub fn deinit(self: *WasiHost) void {
        self.closeDynamicFds();
    }

    pub fn setRootDir(self: *WasiHost, dir: []const u8) void {
        const clean = std.mem.trimEnd(u8, if (dir.len > 0) dir else ".", "/\\");
        const eff = if (clean.len > 0) clean else ".";
        const n = @min(eff.len, self.root_dir_buf.len);
        @memcpy(self.root_dir_buf[0..n], eff[0..n]);
        self.root_dir_len = n;
    }

    pub fn setSecondaryReadOnlyDir(self: *WasiHost, dir: []const u8) void {
        const clean = std.mem.trimEnd(u8, dir, "/\\");
        const n = @min(clean.len, self.secondary_ro_buf.len);
        if (n > 0) @memcpy(self.secondary_ro_buf[0..n], clean[0..n]);
        self.secondary_ro_len = n;
    }

    pub fn rootDir(self: *const WasiHost) []const u8 {
        return self.root_dir_buf[0..self.root_dir_len];
    }

    pub fn secondaryRoDir(self: *const WasiHost) []const u8 {
        return self.secondary_ro_buf[0..self.secondary_ro_len];
    }

    pub fn closeDynamicFds(self: *WasiHost) void {
        for (self.fds[BaseDynamicFd..]) |*e| {
            closeEntry(e);
        }
    }

    pub fn resetFds(self: *WasiHost) void {
        self.closeDynamicFds();
        self.fds[0] = .{ .kind = .stdin };
        self.fds[1] = .{ .kind = .stdout };
        self.fds[2] = .{ .kind = .stderr };
        self.fds[3] = .{ .kind = .preopen_dir };
        self.fds[3].path_buf[0] = '.';
        self.fds[3].path_buf[1] = 0;
        self.fds[3].path_len = 1;
        self.fds[4] = .{ .kind = .preopen_dir };
        self.fds[4].path_buf[0] = '/';
        self.fds[4].path_buf[1] = 0;
        self.fds[4].path_len = 1;
    }

    fn closeEntry(e: *FdEntry) void {
        if (e.fp) |fp| {
            _ = c_stdio.fclose(fp);
            e.fp = null;
        }
        if (e.dirp) |dp| {
            _ = fs_util.closedir(dp);
            e.dirp = null;
        }
        e.* = .{};
    }

    fn allocFdSlot(self: *WasiHost) ?i32 {
        var i: usize = BaseDynamicFd;
        while (i < self.fds.len) : (i += 1) {
            if (self.fds[i].kind == .empty) return @intCast(i);
        }
        return null;
    }

    fn hasParentTraversal(path: []const u8) bool {
        var it = std.mem.splitScalar(u8, path, '/');
        while (it.next()) |seg| {
            if (std.mem.eql(u8, seg, "..")) return true;
        }
        var it_bs = std.mem.splitScalar(u8, path, '\\');
        while (it_bs.next()) |seg| {
            if (std.mem.eql(u8, seg, "..")) return true;
        }
        return false;
    }

    fn startsWithDir(path: []const u8, prefix: []const u8) bool {
        if (prefix.len == 0 or path.len < prefix.len) return false;
        if (!std.mem.startsWith(u8, path, prefix)) return false;
        return path.len == prefix.len or path[prefix.len] == '/';
    }

    fn resolveGuestPathZ(
        self: *const WasiHost,
        dirfd: i32,
        raw_rel: []const u8,
        for_write: bool,
        out_z: *[512:0]u8,
    ) ?[:0]u8 {
        if (dirfd < 0 or dirfd >= MaxOpenFds) return null;
        const base_entry = &self.fds[@intCast(dirfd)];
        if (base_entry.kind != .preopen_dir and base_entry.kind != .dir) return null;

        if (hasParentTraversal(raw_rel)) return null;

        const trimmed = std.mem.trimStart(u8, raw_rel, "/");
        if (raw_rel.len > 0 and (raw_rel[0] == '/' or (base_entry.kind == .preopen_dir and base_entry.path_buf[0] == '/'))) {
            // Absolute path inside guest (wasi-libc strips leading "/" when passing against "/" preopen fd=4)
            var abs_buf: [512]u8 = @splat(0);
            const abs_len = 1 + trimmed.len;
            const abs_path: []const u8 = if (abs_len < abs_buf.len) blk: {
                abs_buf[0] = '/';
                if (trimmed.len > 0) @memcpy(abs_buf[1..abs_len], trimmed);
                break :blk abs_buf[0..abs_len];
            } else "";

            if (abs_path.len > 0 and abs_path.len < out_z.len) {
                if (startsWithDir(abs_path, self.rootDir())) {
                    @memcpy(out_z[0..abs_path.len], abs_path);
                    out_z[abs_path.len] = 0;
                    return out_z[0..abs_path.len :0];
                }
                if (!for_write and self.secondaryRoDir().len > 0 and startsWithDir(abs_path, self.secondaryRoDir())) {
                    @memcpy(out_z[0..abs_path.len], abs_path);
                    out_z[abs_path.len] = 0;
                    return out_z[0..abs_path.len :0];
                }
                if (!self.sandbox_strict and !for_write) {
                    @memcpy(out_z[0..abs_path.len], abs_path);
                    out_z[abs_path.len] = 0;
                    return out_z[0..abs_path.len :0];
                }
            }
            if (self.sandbox_strict and (for_write or base_entry.path_buf[0] != '/')) {
                return null;
            }
            // Fallback: map virtual "/" or existing read-only asset paths under "/" preopen
            if (trimmed.len == 0) {
                return fs_util.resolvePathInDirZ(self.rootDir(), ".", out_z);
            }
            if (fs_util.resolvePathInDirZ(self.rootDir(), trimmed, out_z)) |cand| {
                if (!self.sandbox_strict or (!for_write and fs_util.pathExistsOnDisk(cand.ptr))) return cand;
            }
            if (!for_write and self.secondaryRoDir().len > 0) {
                if (fs_util.resolvePathInDirZ(self.secondaryRoDir(), trimmed, out_z)) |cand| {
                    if (fs_util.pathExistsOnDisk(cand.ptr)) return cand;
                }
            }
            return null;
        }

        // Relative path under dirfd
        if (base_entry.kind == .dir and base_entry.path_len > 0) {
            const base_dir = base_entry.path_buf[0..base_entry.path_len];
            return fs_util.resolvePathInDirZ(base_dir, if (raw_rel.len > 0) raw_rel else ".", out_z);
        }

        const clean_rel = if (std.mem.startsWith(u8, raw_rel, "./")) raw_rel[2..] else raw_rel;
        if (!for_write and self.secondaryRoDir().len > 0) {
            if (fs_util.resolvePathInDirZ(self.rootDir(), clean_rel, out_z)) |cand| {
                if (fs_util.pathExistsOnDisk(cand.ptr)) return cand;
            }
            if (fs_util.resolvePathInDirZ(self.secondaryRoDir(), clean_rel, out_z)) |cand| {
                if (fs_util.pathExistsOnDisk(cand.ptr)) return cand;
            }
        }
        return fs_util.resolvePathInDirZ(self.rootDir(), clean_rel, out_z);
    }

    fn writeFilestat(rt: *WasmInstance, out_ptr: u32, path_z: [*:0]const u8) WasmError!u16 {
        if (!fs_util.pathExistsOnDisk(path_z)) return @backingInt(wasi.errno_t.NOENT);
        const is_dir = fs_util.isDirectoryOnDisk(path_z);
        const sz: u64 = if (is_dir) 0 else @intCast(fs_util.regularFileSizeOnDisk(path_z) orelse 0);
        const mt_ns_i = fs_util.fileMtimeNs(path_z) orelse 0;
        const mt_ns: u64 = if (mt_ns_i > 0) @intCast(mt_ns_i) else 0;
        const ino = fs_util.statMtimeHash(path_z);

        var buf: [64]u8 = @splat(0);
        std.mem.writeInt(u64, buf[0..8], 1, .little); // dev
        std.mem.writeInt(u64, buf[8..16], ino, .little); // ino
        buf[16] = @backingInt(if (is_dir) wasi.filetype_t.DIRECTORY else wasi.filetype_t.REGULAR_FILE);
        std.mem.writeInt(u64, buf[24..32], 1, .little); // nlink
        std.mem.writeInt(u64, buf[32..40], sz, .little); // size
        std.mem.writeInt(u64, buf[40..48], mt_ns, .little); // atim
        std.mem.writeInt(u64, buf[48..56], mt_ns, .little); // mtim
        std.mem.writeInt(u64, buf[56..64], mt_ns, .little); // ctim
        try rt.writeSlice(out_ptr, &buf);
        return @backingInt(wasi.errno_t.SUCCESS);
    }

    fn clockNs(clock_id: u32) i64 {
        const io = std.Options.debug_io;
        return switch (clock_id) {
            0 => @intCast(@max(@as(i96, 0), std.Io.Clock.real.now(io).nanoseconds)),
            else => @intCast(@max(@as(i96, 0), std.Io.Clock.awake.now(io).nanoseconds)),
        };
    }

    pub fn handleImport(
        self: *WasiHost,
        rt: *WasmInstance,
        name: []const u8,
        args: []const Value,
    ) WasmError!Value {
        const E = wasi.errno_t;

        if (std.mem.eql(u8, name, "proc_exit")) {
            if (args.len >= 1) rt.exit_code = @bitCast(try args[0].asI32());
            rt.exited = true;
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, name, "args_sizes_get")) {
            if (args.len < 2) return error.InvalidType;
            try rt.writeU32(@bitCast(try args[0].asI32()), 0);
            try rt.writeU32(@bitCast(try args[1].asI32()), 0);
            return .{ .i32 = @backingInt(E.SUCCESS) };
        } else if (std.mem.eql(u8, name, "args_get")) {
            return .{ .i32 = @backingInt(E.SUCCESS) };
        } else if (std.mem.eql(u8, name, "environ_sizes_get")) {
            if (args.len < 2) return error.InvalidType;
            const home_len = 5 + self.rootDir().len + 1; // "HOME=<root>\0"
            try rt.writeU32(@bitCast(try args[0].asI32()), 1);
            try rt.writeU32(@bitCast(try args[1].asI32()), @intCast(home_len));
            return .{ .i32 = @backingInt(E.SUCCESS) };
        } else if (std.mem.eql(u8, name, "environ_get")) {
            if (args.len < 2) return error.InvalidType;
            const env_ptrs: u32 = @bitCast(try args[0].asI32());
            const env_buf: u32 = @bitCast(try args[1].asI32());
            try rt.writeU32(env_ptrs, env_buf);
            try rt.writeSlice(env_buf, "HOME=");
            try rt.writeSlice(env_buf + 5, self.rootDir());
            try rt.writeSlice(env_buf + 5 + @as(u32, @intCast(self.rootDir().len)), &.{0});
            return .{ .i32 = @backingInt(E.SUCCESS) };
        } else if (std.mem.eql(u8, name, "clock_res_get")) {
            if (args.len < 2) return error.InvalidType;
            try rt.writeU64(@bitCast(try args[1].asI32()), 1000);
            return .{ .i32 = @backingInt(E.SUCCESS) };
        } else if (std.mem.eql(u8, name, "clock_time_get")) {
            if (args.len < 3) return error.InvalidType;
            const clk: u32 = @bitCast(try args[0].asI32());
            const out_ptr: u32 = @bitCast(try args[2].asI32());
            const ns: u64 = @intCast(@max(0, clockNs(clk)));
            try rt.writeU64(out_ptr, ns);
            return .{ .i32 = @backingInt(E.SUCCESS) };
        } else if (std.mem.eql(u8, name, "random_get")) {
            if (args.len < 2) return error.InvalidType;
            const ptr: u32 = @bitCast(try args[0].asI32());
            const len: u32 = @bitCast(try args[1].asI32());
            const off = try rt.checkMem(ptr, len);
            if (len > 0) self.prng.random().bytes(rt.mem.items[off .. off + len]);
            return .{ .i32 = @backingInt(E.SUCCESS) };
        } else if (std.mem.eql(u8, name, "sched_yield")) {
            return .{ .i32 = @backingInt(E.SUCCESS) };
        } else if (std.mem.eql(u8, name, "fd_prestat_get")) {
            if (args.len < 2) return error.InvalidType;
            const fd = try args[0].asI32();
            const out_ptr: u32 = @bitCast(try args[1].asI32());
            if (fd < 0 or fd >= MaxOpenFds) return .{ .i32 = @backingInt(E.BADF) };
            const e = &self.fds[@intCast(fd)];
            if (e.kind != .preopen_dir) return .{ .i32 = @backingInt(E.BADF) };
            var prestat_buf: [8]u8 = @splat(0);
            prestat_buf[0] = 0; // __WASI_PREOPENTYPE_DIR
            std.mem.writeInt(u32, prestat_buf[4..8], e.path_len, .little);
            try rt.writeSlice(out_ptr, &prestat_buf);
            return .{ .i32 = @backingInt(E.SUCCESS) };
        } else if (std.mem.eql(u8, name, "fd_prestat_dir_name")) {
            if (args.len < 3) return error.InvalidType;
            const fd = try args[0].asI32();
            const path_ptr: u32 = @bitCast(try args[1].asI32());
            const path_len: u32 = @bitCast(try args[2].asI32());
            if (fd < 0 or fd >= MaxOpenFds) return .{ .i32 = @backingInt(E.BADF) };
            const e = &self.fds[@intCast(fd)];
            if (e.kind != .preopen_dir) return .{ .i32 = @backingInt(E.BADF) };
            if (path_len < e.path_len) return .{ .i32 = @backingInt(E.NAMETOOLONG) };
            try rt.writeSlice(path_ptr, e.path_buf[0..e.path_len]);
            return .{ .i32 = @backingInt(E.SUCCESS) };
        } else if (std.mem.eql(u8, name, "fd_fdstat_get")) {
            if (args.len < 2) return error.InvalidType;
            const fd = try args[0].asI32();
            const out_ptr: u32 = @bitCast(try args[1].asI32());
            if (fd < 0 or fd >= MaxOpenFds) return .{ .i32 = @backingInt(E.BADF) };
            const e = &self.fds[@intCast(fd)];
            if (e.kind == .empty) return .{ .i32 = @backingInt(E.BADF) };
            var buf: [24]u8 = @splat(0);
            buf[0] = switch (e.kind) {
                .stdin, .stdout, .stderr => @backingInt(wasi.filetype_t.CHARACTER_DEVICE),
                .preopen_dir, .dir => @backingInt(wasi.filetype_t.DIRECTORY),
                .file => @backingInt(wasi.filetype_t.REGULAR_FILE),
                .empty => 0,
            };
            if (e.is_append) std.mem.writeInt(u16, buf[2..4], 1, .little);
            const all_rights: u64 = 0xFFFF_FFFF;
            std.mem.writeInt(u64, buf[8..16], all_rights, .little);
            std.mem.writeInt(u64, buf[16..24], all_rights, .little);
            try rt.writeSlice(out_ptr, &buf);
            return .{ .i32 = @backingInt(E.SUCCESS) };
        } else if (std.mem.eql(u8, name, "fd_fdstat_set_flags") or std.mem.eql(u8, name, "fd_fdstat_set_rights") or std.mem.eql(u8, name, "fd_advise") or std.mem.eql(u8, name, "fd_sync") or std.mem.eql(u8, name, "fd_datasync")) {
            return .{ .i32 = @backingInt(E.SUCCESS) };
        } else if (std.mem.eql(u8, name, "fd_close")) {
            if (args.len < 1) return error.InvalidType;
            const fd = try args[0].asI32();
            if (fd < BaseDynamicFd or fd >= MaxOpenFds) {
                return .{ .i32 = if (fd >= 0 and fd < BaseDynamicFd) @backingInt(E.SUCCESS) else @backingInt(E.BADF) };
            }
            const e = &self.fds[@intCast(fd)];
            if (e.kind == .empty) return .{ .i32 = @backingInt(E.BADF) };
            closeEntry(e);
            return .{ .i32 = @backingInt(E.SUCCESS) };
        } else if (std.mem.eql(u8, name, "path_open")) {
            if (args.len < 9) return error.InvalidType;
            const dirfd = try args[0].asI32();
            const path_ptr: u32 = @bitCast(try args[2].asI32());
            const path_len: u32 = @bitCast(try args[3].asI32());
            const oflags: u32 = @bitCast(try args[4].asI32());
            const rights_base: u64 = @bitCast(try args[5].asI64());
            const fdflags: u32 = @bitCast(try args[7].asI32());
            const out_fd_ptr: u32 = @bitCast(try args[8].asI32());

            const raw_path = try rt.readSlice(path_ptr, @min(path_len, 490));
            const want_creat = (oflags & 1) != 0;
            const want_dir = (oflags & 2) != 0;
            const want_excl = (oflags & 4) != 0;
            const want_trunc = (oflags & 8) != 0;
            const want_write = ((rights_base & (1 << 6)) != 0) or want_creat or want_trunc;
            const want_append = (fdflags & 1) != 0;

            var path_z: [512:0]u8 = @splat(0);
            const resolved = self.resolveGuestPathZ(dirfd, raw_path, want_write, &path_z) orelse {
                return .{ .i32 = @backingInt(E.ACCES) };
            };

            const slot = self.allocFdSlot() orelse return .{ .i32 = @backingInt(E.NFILE) };
            const is_dir_disk = fs_util.isDirectoryOnDisk(resolved.ptr);
            if (want_dir or is_dir_disk) {
                if (!is_dir_disk) return .{ .i32 = if (fs_util.pathExistsOnDisk(resolved.ptr)) @backingInt(E.NOTDIR) else @backingInt(E.NOENT) };
                const dp = fs_util.opendir(resolved.ptr) orelse return .{ .i32 = @backingInt(E.NOENT) };
                var e = &self.fds[@intCast(slot)];
                e.* = .{ .kind = .dir, .dirp = dp };
                @memcpy(e.path_buf[0..resolved.len], resolved);
                e.path_buf[resolved.len] = 0;
                e.path_len = @intCast(resolved.len);
                try rt.writeU32(out_fd_ptr, @bitCast(slot));
                return .{ .i32 = @backingInt(E.SUCCESS) };
            }

            if (want_excl and fs_util.pathExistsOnDisk(resolved.ptr)) {
                return .{ .i32 = @backingInt(E.EXIST) };
            }

            const mode_z: [*:0]const u8 = if (want_trunc and want_write)
                "w+b"
            else if (want_creat and want_write)
                (if (fs_util.pathExistsOnDisk(resolved.ptr)) "r+b" else "w+b")
            else if (want_write)
                (if (want_append) "a+b" else "r+b")
            else
                "rb";

            const fp = c_stdio.fopen(resolved.ptr, mode_z) orelse {
                return .{ .i32 = if (want_write) @backingInt(E.ACCES) else @backingInt(E.NOENT) };
            };
            var e = &self.fds[@intCast(slot)];
            e.* = .{
                .kind = .file,
                .fp = fp,
                .is_append = want_append,
            };
            @memcpy(e.path_buf[0..resolved.len], resolved);
            e.path_buf[resolved.len] = 0;
            e.path_len = @intCast(resolved.len);
            try rt.writeU32(out_fd_ptr, @bitCast(slot));
            return .{ .i32 = @backingInt(E.SUCCESS) };
        } else if (std.mem.eql(u8, name, "fd_read") or std.mem.eql(u8, name, "fd_pread")) {
            const is_pread = std.mem.eql(u8, name, "fd_pread");
            if (args.len < (if (is_pread) @as(usize, 5) else 4)) return error.InvalidType;
            const fd = try args[0].asI32();
            const iovs_ptr: u32 = @bitCast(try args[1].asI32());
            const iovs_len: u32 = @bitCast(try args[2].asI32());
            const offset: u64 = if (is_pread) @bitCast(try args[3].asI64()) else 0;
            const nread_ptr: u32 = @bitCast(try args[if (is_pread) 4 else 3].asI32());

            if (fd < 0 or fd >= MaxOpenFds) return .{ .i32 = @backingInt(E.BADF) };
            const e = &self.fds[@intCast(fd)];
            if (e.kind == .stdin) {
                try rt.writeU32(nread_ptr, 0);
                return .{ .i32 = @backingInt(E.SUCCESS) };
            }
            if (e.kind != .file) return .{ .i32 = @backingInt(E.BADF) };
            const fp = e.fp orelse return .{ .i32 = @backingInt(E.BADF) };

            var saved_pos: c_long = 0;
            if (is_pread) {
                saved_pos = c_stdio.ftell(fp);
                _ = c_stdio.fseek(fp, @intCast(offset), c_stdio.SEEK_SET);
            }
            defer if (is_pread and saved_pos >= 0) {
                _ = c_stdio.fseek(fp, saved_pos, c_stdio.SEEK_SET);
            };

            var total: u32 = 0;
            for (0..@min(iovs_len, 64)) |i| {
                const iov_off = iovs_ptr + @as(u32, @intCast(i)) * 8;
                const buf_ptr = try rt.readU32(iov_off);
                const buf_len = try rt.readU32(iov_off + 4);
                if (buf_len == 0) continue;
                const mem_off = try rt.checkMem(buf_ptr, buf_len);
                const got = c_stdio.fread(rt.mem.items[mem_off..].ptr, 1, buf_len, fp);
                total +|= @intCast(got);
                if (got < buf_len) break;
            }
            try rt.writeU32(nread_ptr, total);
            return .{ .i32 = @backingInt(E.SUCCESS) };
        } else if (std.mem.eql(u8, name, "fd_write") or std.mem.eql(u8, name, "fd_pwrite")) {
            const is_pwrite = std.mem.eql(u8, name, "fd_pwrite");
            if (args.len < (if (is_pwrite) @as(usize, 5) else 4)) return error.InvalidType;
            const fd = try args[0].asI32();
            const iovs_ptr: u32 = @bitCast(try args[1].asI32());
            const iovs_len: u32 = @bitCast(try args[2].asI32());
            const offset: u64 = if (is_pwrite) @bitCast(try args[3].asI64()) else 0;
            const nwritten_ptr: u32 = @bitCast(try args[if (is_pwrite) 4 else 3].asI32());

            if (fd < 0 or fd >= MaxOpenFds) return .{ .i32 = @backingInt(E.BADF) };
            const e = &self.fds[@intCast(fd)];
            if (e.kind == .stdout or e.kind == .stderr) {
                var total: u32 = 0;
                for (0..@min(iovs_len, 64)) |i| {
                    const iov_off = iovs_ptr + @as(u32, @intCast(i)) * 8;
                    const buf_ptr = try rt.readU32(iov_off);
                    const buf_len = try rt.readU32(iov_off + 4);
                    if (buf_len == 0) continue;
                    const slice = try rt.readSlice(buf_ptr, buf_len);
                    _ = std.c.write(2, slice.ptr, slice.len);
                    total +|= buf_len;
                }
                try rt.writeU32(nwritten_ptr, total);
                return .{ .i32 = @backingInt(E.SUCCESS) };
            }
            if (e.kind != .file) return .{ .i32 = @backingInt(E.BADF) };
            const fp = e.fp orelse return .{ .i32 = @backingInt(E.BADF) };

            var saved_pos: c_long = 0;
            if (is_pwrite) {
                saved_pos = c_stdio.ftell(fp);
                _ = c_stdio.fseek(fp, @intCast(offset), c_stdio.SEEK_SET);
            }
            defer if (is_pwrite and saved_pos >= 0) {
                _ = c_stdio.fseek(fp, saved_pos, c_stdio.SEEK_SET);
            };

            var total: u32 = 0;
            for (0..@min(iovs_len, 64)) |i| {
                const iov_off = iovs_ptr + @as(u32, @intCast(i)) * 8;
                const buf_ptr = try rt.readU32(iov_off);
                const buf_len = try rt.readU32(iov_off + 4);
                if (buf_len == 0) continue;
                const slice = try rt.readSlice(buf_ptr, buf_len);
                const put = c_stdio.fwrite(slice.ptr, 1, slice.len, fp);
                total +|= @intCast(put);
                if (put < buf_len) break;
            }
            try rt.writeU32(nwritten_ptr, total);
            return .{ .i32 = @backingInt(E.SUCCESS) };
        } else if (std.mem.eql(u8, name, "fd_seek")) {
            if (args.len < 4) return error.InvalidType;
            const fd = try args[0].asI32();
            const offset = try args[1].asI64();
            const whence: u32 = @bitCast(try args[2].asI32());
            const newoff_ptr: u32 = @bitCast(try args[3].asI32());
            if (fd < 0 or fd >= MaxOpenFds) return .{ .i32 = @backingInt(E.BADF) };
            const e = &self.fds[@intCast(fd)];
            if (e.kind != .file) return .{ .i32 = @backingInt(E.SPIPE) };
            const fp = e.fp orelse return .{ .i32 = @backingInt(E.BADF) };
            const c_whence: c_int = switch (whence) {
                0 => c_stdio.SEEK_SET,
                1 => c_stdio.SEEK_CUR,
                2 => c_stdio.SEEK_END,
                else => return .{ .i32 = @backingInt(E.INVAL) },
            };
            if (c_stdio.fseek(fp, @intCast(offset), c_whence) != 0) {
                return .{ .i32 = @backingInt(E.INVAL) };
            }
            const pos = c_stdio.ftell(fp);
            try rt.writeU64(newoff_ptr, if (pos >= 0) @intCast(pos) else 0);
            return .{ .i32 = @backingInt(E.SUCCESS) };
        } else if (std.mem.eql(u8, name, "fd_tell")) {
            if (args.len < 2) return error.InvalidType;
            const fd = try args[0].asI32();
            const newoff_ptr: u32 = @bitCast(try args[1].asI32());
            if (fd < 0 or fd >= MaxOpenFds) return .{ .i32 = @backingInt(E.BADF) };
            const e = &self.fds[@intCast(fd)];
            if (e.kind != .file) return .{ .i32 = @backingInt(E.SPIPE) };
            const fp = e.fp orelse return .{ .i32 = @backingInt(E.BADF) };
            const pos = c_stdio.ftell(fp);
            try rt.writeU64(newoff_ptr, if (pos >= 0) @intCast(pos) else 0);
            return .{ .i32 = @backingInt(E.SUCCESS) };
        } else if (std.mem.eql(u8, name, "fd_filestat_get")) {
            if (args.len < 2) return error.InvalidType;
            const fd = try args[0].asI32();
            const out_ptr: u32 = @bitCast(try args[1].asI32());
            if (fd < 0 or fd >= MaxOpenFds) return .{ .i32 = @backingInt(E.BADF) };
            const e = &self.fds[@intCast(fd)];
            if (e.kind == .empty) return .{ .i32 = @backingInt(E.BADF) };
            if (e.kind == .file or e.kind == .dir) {
                return .{ .i32 = try writeFilestat(rt, out_ptr, &e.path_buf) };
            }
            var buf: [64]u8 = @splat(0);
            buf[16] = @backingInt(if (e.kind == .preopen_dir) wasi.filetype_t.DIRECTORY else wasi.filetype_t.CHARACTER_DEVICE);
            try rt.writeSlice(out_ptr, &buf);
            return .{ .i32 = @backingInt(E.SUCCESS) };
        } else if (std.mem.eql(u8, name, "path_filestat_get")) {
            if (args.len < 5) return error.InvalidType;
            const dirfd = try args[0].asI32();
            const path_ptr: u32 = @bitCast(try args[2].asI32());
            const path_len: u32 = @bitCast(try args[3].asI32());
            const out_ptr: u32 = @bitCast(try args[4].asI32());
            const raw_path = try rt.readSlice(path_ptr, @min(path_len, 490));
            var path_z: [512:0]u8 = @splat(0);
            const resolved = self.resolveGuestPathZ(dirfd, raw_path, false, &path_z) orelse {
                return .{ .i32 = @backingInt(E.NOENT) };
            };
            return .{ .i32 = try writeFilestat(rt, out_ptr, resolved.ptr) };
        } else if (std.mem.eql(u8, name, "fd_filestat_set_size") or std.mem.eql(u8, name, "fd_filestat_set_times") or std.mem.eql(u8, name, "path_filestat_set_times")) {
            return .{ .i32 = @backingInt(E.SUCCESS) };
        } else if (std.mem.eql(u8, name, "fd_readdir")) {
            if (args.len < 5) return error.InvalidType;
            const fd = try args[0].asI32();
            const buf_ptr: u32 = @bitCast(try args[1].asI32());
            const buf_len: u32 = @bitCast(try args[2].asI32());
            const cookie: u64 = @bitCast(try args[3].asI64());
            const used_ptr: u32 = @bitCast(try args[4].asI32());

            if (fd < 0 or fd >= MaxOpenFds) return .{ .i32 = @backingInt(E.BADF) };
            const e = &self.fds[@intCast(fd)];
            if (e.kind != .dir) return .{ .i32 = @backingInt(E.BADF) };

            if (cookie == 0 or cookie != e.dir_cookie) {
                if (e.dirp) |dp| _ = fs_util.closedir(dp);
                e.dirp = fs_util.opendir(&e.path_buf);
                e.dir_cookie = 0;
                const dp = e.dirp orelse return .{ .i32 = @backingInt(E.IO) };
                var skipped: u64 = 0;
                while (skipped < cookie) : (skipped += 1) {
                    if (fs_util.readdir(dp) == null) break;
                    e.dir_cookie += 1;
                }
            }

            const dp = e.dirp orelse {
                try rt.writeU32(used_ptr, 0);
                return .{ .i32 = @backingInt(E.SUCCESS) };
            };

            const out_off = try rt.checkMem(buf_ptr, buf_len);
            var pos: usize = 0;
            while (pos < buf_len) {
                const ent = fs_util.readdir(dp) orelse break;
                e.dir_cookie += 1;
                const ent_name = fs_util.direntName(ent);
                const hdr_size: usize = 24;
                if (pos + hdr_size > buf_len) {
                    // Signal buffer full by copying partial header if space > 0, matching WASI spec
                    var hdr: [24]u8 = @splat(0);
                    std.mem.writeInt(u64, hdr[0..8], e.dir_cookie, .little);
                    std.mem.writeInt(u64, hdr[8..16], ent.d_ino, .little);
                    std.mem.writeInt(u32, hdr[16..20], @intCast(ent_name.len), .little);
                    hdr[20] = if (ent.d_type == fs_util.DT_DIR) 3 else if (ent.d_type == fs_util.DT_LNK) 7 else 4;
                    const partial = buf_len - pos;
                    @memcpy(rt.mem.items[out_off + pos .. out_off + buf_len], hdr[0..partial]);
                    pos = buf_len;
                    break;
                }
                var hdr: [24]u8 = @splat(0);
                std.mem.writeInt(u64, hdr[0..8], e.dir_cookie, .little);
                std.mem.writeInt(u64, hdr[8..16], ent.d_ino, .little);
                std.mem.writeInt(u32, hdr[16..20], @intCast(ent_name.len), .little);
                hdr[20] = if (ent.d_type == fs_util.DT_DIR) 3 else if (ent.d_type == fs_util.DT_LNK) 7 else 4;
                @memcpy(rt.mem.items[out_off + pos .. out_off + pos + hdr_size], &hdr);
                pos += hdr_size;
                const avail = buf_len - pos;
                const copy_n = @min(avail, ent_name.len);
                if (copy_n > 0) {
                    @memcpy(rt.mem.items[out_off + pos .. out_off + pos + copy_n], ent_name[0..copy_n]);
                    pos += copy_n;
                }
                if (copy_n < ent_name.len) break;
            }
            try rt.writeU32(used_ptr, @intCast(pos));
            return .{ .i32 = @backingInt(E.SUCCESS) };
        } else if (std.mem.eql(u8, name, "path_create_directory")) {
            if (args.len < 3) return error.InvalidType;
            const dirfd = try args[0].asI32();
            const path_ptr: u32 = @bitCast(try args[1].asI32());
            const path_len: u32 = @bitCast(try args[2].asI32());
            const raw_path = try rt.readSlice(path_ptr, @min(path_len, 490));
            var path_z: [512:0]u8 = @splat(0);
            const resolved = self.resolveGuestPathZ(dirfd, raw_path, true, &path_z) orelse return .{ .i32 = @backingInt(E.ACCES) };
            return .{ .i32 = if (fs_util.mkdir(resolved.ptr, 0o755) == 0) @backingInt(E.SUCCESS) else @backingInt(E.EXIST) };
        } else if (std.mem.eql(u8, name, "path_remove_directory")) {
            if (args.len < 3) return error.InvalidType;
            const dirfd = try args[0].asI32();
            const path_ptr: u32 = @bitCast(try args[1].asI32());
            const path_len: u32 = @bitCast(try args[2].asI32());
            const raw_path = try rt.readSlice(path_ptr, @min(path_len, 490));
            var path_z: [512:0]u8 = @splat(0);
            const resolved = self.resolveGuestPathZ(dirfd, raw_path, true, &path_z) orelse return .{ .i32 = @backingInt(E.ACCES) };
            return .{ .i32 = if (fs_util.rmdir(resolved.ptr) == 0) @backingInt(E.SUCCESS) else @backingInt(E.NOENT) };
        } else if (std.mem.eql(u8, name, "path_unlink_file")) {
            if (args.len < 3) return error.InvalidType;
            const dirfd = try args[0].asI32();
            const path_ptr: u32 = @bitCast(try args[1].asI32());
            const path_len: u32 = @bitCast(try args[2].asI32());
            const raw_path = try rt.readSlice(path_ptr, @min(path_len, 490));
            var path_z: [512:0]u8 = @splat(0);
            const resolved = self.resolveGuestPathZ(dirfd, raw_path, true, &path_z) orelse return .{ .i32 = @backingInt(E.ACCES) };
            return .{ .i32 = if (fs_util.unlink(resolved.ptr) == 0) @backingInt(E.SUCCESS) else @backingInt(E.NOENT) };
        } else if (std.mem.eql(u8, name, "path_rename")) {
            if (args.len < 6) return error.InvalidType;
            const old_fd = try args[0].asI32();
            const old_ptr: u32 = @bitCast(try args[1].asI32());
            const old_len: u32 = @bitCast(try args[2].asI32());
            const new_fd = try args[3].asI32();
            const new_ptr: u32 = @bitCast(try args[4].asI32());
            const new_len: u32 = @bitCast(try args[5].asI32());
            const old_raw = try rt.readSlice(old_ptr, @min(old_len, 490));
            const new_raw = try rt.readSlice(new_ptr, @min(new_len, 490));
            var old_z: [512:0]u8 = @splat(0);
            var new_z: [512:0]u8 = @splat(0);
            const old_res = self.resolveGuestPathZ(old_fd, old_raw, true, &old_z) orelse return .{ .i32 = @backingInt(E.ACCES) };
            const new_res = self.resolveGuestPathZ(new_fd, new_raw, true, &new_z) orelse return .{ .i32 = @backingInt(E.ACCES) };
            return .{ .i32 = if (fs_util.rename(old_res.ptr, new_res.ptr) == 0) @backingInt(E.SUCCESS) else @backingInt(E.NOENT) };
        } else if (std.mem.eql(u8, name, "path_readlink")) {
            return .{ .i32 = @backingInt(E.INVAL) };
        } else if (std.mem.eql(u8, name, "poll_oneoff")) {
            if (args.len < 4) return error.InvalidType;
            try rt.writeU32(@bitCast(try args[3].asI32()), 0);
            return .{ .i32 = @backingInt(E.NOSYS) };
        }

        return .{ .i32 = @backingInt(E.NOSYS) };
    }
};

test "WasiHost preopen stats and sandbox traversal guards" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [512]u8 = undefined;
    const root_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &root_buf);
    const root_abs = root_buf[0..root_len];

    var wh = WasiHost.init(root_abs, true);
    defer wh.deinit();

    var out_z: [512:0]u8 = @splat(0);
    // Reject parent escape
    try std.testing.expectEqual(@as(?[:0]u8, null), wh.resolveGuestPathZ(3, "../etc/passwd", false, &out_z));
    // Reject write outside root when strict
    try std.testing.expectEqual(@as(?[:0]u8, null), wh.resolveGuestPathZ(3, "/tmp/outside.txt", true, &out_z));
    // Allow relative path within root
    const inside = wh.resolveGuestPathZ(3, "src/main.zig", true, &out_z);
    try std.testing.expect(inside != null);
    try std.testing.expect(std.mem.endsWith(u8, inside.?, "/src/main.zig"));
}
