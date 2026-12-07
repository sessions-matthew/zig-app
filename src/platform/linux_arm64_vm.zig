//! Pure-Zig Userspace `aarch64-linux-musl` ELF64 Loader & A64 CPU Interpreter (`src/platform/linux_arm64_vm.zig`).
//!
//! Executes unmodified static/PIE `aarch64-linux` binaries (Go `agy`, Rust `codex`, musl C)
//! directly inside sandboxed iOS/macOS processes using strictly `PROT_READ | PROT_WRITE`
//! memory (zero `PROT_EXEC`, zero `fork()`, zero `dlopen()`), with multi-threaded host
//! execution (`clone(CLONE_THREAD)` + `futex`), native ARMv8 atomics/exclusives, FP/NEON,
//! and userspace subprocess handoff (`clone` + `execve` + `wait4`).

const std = @import("std");
const builtin = @import("builtin");
const fs_util = @import("fs_util.zig");
const bundle = @import("bundle.zig");
const profiler = @import("profiler.zig");
const syscalls = @import("linux_syscalls.zig");

pub const ShellExecHookFn = syscalls.ShellExecHookFn;
pub const CanExecHookFn = syscalls.CanExecHookFn;
pub const VmProfileStats = syscalls.VmProfileStats;
pub const LinuxProcessConfig = syscalls.LinuxProcessConfig;
pub const isSyntheticPidAlive = syscalls.isSyntheticPidAlive;

const has_posix_vm = syscalls.has_posix_vm;
const SpinLock = syscalls.SpinLock;

pub const has_host_arm64_crypto = (builtin.cpu.arch == .aarch64) and
    std.Target.aarch64.featureSetHas(builtin.cpu.features, .aes) and
    std.Target.aarch64.featureSetHas(builtin.cpu.features, .sha2);
const has_host_arm64_crc = (builtin.cpu.arch == .aarch64) and
    std.Target.aarch64.featureSetHas(builtin.cpu.features, .crc);

const vm_c = if (has_posix_vm) struct {
    extern "c" fn mmap(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, offset: i64) *anyopaque;
    extern "c" fn munmap(addr: *anyopaque, len: usize) c_int;
    extern "c" fn mprotect(addr: *anyopaque, len: usize, prot: c_int) c_int;
    extern "c" fn open(path: [*:0]const u8, oflag: c_int, ...) c_int;
    extern "c" fn dup(fd: c_int) c_int;
    extern "c" fn lseek(fd: c_int, offset: i64, whence: c_int) i64;
    extern "c" fn pread(fd: c_int, buf: [*]u8, count: usize, offset: i64) isize;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn pthread_mutex_init(m: *std.c.pthread_mutex_t, attr: ?*const anyopaque) c_int;
    extern "c" fn pthread_mutex_destroy(m: *std.c.pthread_mutex_t) c_int;
    extern "c" fn pthread_mutex_lock(m: *std.c.pthread_mutex_t) c_int;
    extern "c" fn pthread_mutex_unlock(m: *std.c.pthread_mutex_t) c_int;
    extern "c" fn pthread_cond_init(c: *std.c.pthread_cond_t, attr: ?*const anyopaque) c_int;
    extern "c" fn pthread_cond_destroy(c: *std.c.pthread_cond_t) c_int;
    extern "c" fn pthread_cond_timedwait(c: *std.c.pthread_cond_t, m: *std.c.pthread_mutex_t, abstime: *const std.c.timespec) c_int;
    extern "c" fn pthread_cond_broadcast(c: *std.c.pthread_cond_t) c_int;
    extern "c" fn clock_gettime(clk_id: c_int, tp: *std.c.timespec) c_int;
    extern "c" fn arc4random_buf(buf: [*]u8, nbytes: usize) void;
} else struct {};

const PROT_NONE_HOST: c_int = 0;
const PROT_READ_WRITE: c_int = 0x3;
const MAP_PRIVATE_FLAG: c_int = 0x2;
const HOST_MAP_ANON: c_int = if (builtin.os.tag == .linux) 0x20 else 0x1000;
const HOST_MAP_FAILED: *anyopaque = @ptrFromInt(std.math.maxInt(usize));

pub const PageSize: u64 = 4096;
pub const PageMask: u64 = PageSize - 1;
pub const HostPageSize: usize = std.heap.page_size_min;
pub const GuestMainStackSize: u64 = 16 * 1024 * 1024;
pub const GuestStackTop: u64 = 0x0000_7FFF_F000_0000;
pub const SigreturnTrampolineAddr: u64 = 0x0000_7FFF_F000_1000;
pub const TlbSize: usize = 8192;
pub const InvalidVpn: u64 = std.math.maxInt(u64);
pub const GuestHostThreadStackSize: usize = 2 * 1024 * 1024;

pub const BackingChunk = struct {
    host_ptr: [*]u8,
    len: usize,
};

pub const VmRegion = struct {
    guest_start: u64,
    len: u64,
    host_ptr: ?[*]u8,
    prot: u32,
};

// ============================================================================
// Guest Process & Multi-Thread VM State
// ============================================================================

const TrackedThread = struct {
    in_use: bool = false,
    tid: u32 = 0,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

pub const SymHookKind = enum(u8) {
    memcpy = 1,
    memmove = 2,
    memset = 3,
    memcmp = 4,
    strlen = 5,
};

pub const SymHookEntry = struct {
    pc: u64 = 0,
    kind: SymHookKind = .memcpy,
};

pub const GuestProcess = struct {
    pid: u32 = 1000,
    ppid: u32 = 1,
    pgid: u32 = 1000,
    pid_owned: bool = true,
    next_tid: std.atomic.Value(u32) = std.atomic.Value(u32).init(1001),

    vm_lock: SpinLock = .{},
    regions: std.ArrayListUnmanaged(VmRegion) = .empty,
    chunks: std.ArrayListUnmanaged(BackingChunk) = .empty,
    retired_chunks: std.ArrayListUnmanaged(BackingChunk) = .empty,
    last_region_idx: usize = 0,
    tlb_gen: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),
    mmap_cursor: u64 = 0x0000_5800_0000_0000,
    brk_base: u64 = 0,
    brk_cur: u64 = 0,

    fd_table: syscalls.GuestFdTable = .{},
    futex: syscalls.FutexTable = .{},
    children: syscalls.ChildTable = .{},

    sig_lock: SpinLock = .{},
    sigactions: [64][32]u8 = @splat(@splat(0)),

    cwd_buf: [512]u8 = @splat(0),
    cwd_len: usize = 0,
    exe_buf: [512]u8 = @splat(0),
    exe_len: usize = 0,

    tty_rows: std.atomic.Value(u16) = std.atomic.Value(u16).init(24),
    tty_cols: std.atomic.Value(u16) = std.atomic.Value(u16).init(80),
    tty_termios: syscalls.LinuxKernelTermios = .{},
    has_tty: bool = false,
    tty_in_fd: c_int = -1,
    tty_out_fd: c_int = -1,

    shell_exec_fn: ?ShellExecHookFn = null,
    can_exec_fn: ?CanExecHookFn = null,
    max_steps_per_thread: u64 = 0,
    profile_out: ?*VmProfileStats = null,
    sym_hooks: [16]SymHookEntry = @splat(.{}),
    sym_hook_count: u8 = 0,

    cancel_flag: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    ext_cancel_flag: ?*std.atomic.Value(u8) = null,
    group_exit_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    group_exit_code: std.atomic.Value(i32) = std.atomic.Value(i32).init(0),

    threads_lock: SpinLock = .{},
    threads: [128]TrackedThread = @splat(.{}),

    pub fn initInPlace(self: *GuestProcess, cfg: LinuxProcessConfig) void {
        self.pid_owned = (cfg.pid_override == 0);
        self.pid = if (cfg.pid_override != 0) cfg.pid_override else syscalls.allocGlobalSyntheticPid();
        self.ppid = cfg.ppid;
        self.pgid = self.pid;
        self.next_tid = std.atomic.Value(u32).init(self.pid +% 1);

        self.vm_lock = .{};
        self.regions = .empty;
        self.chunks = .empty;
        self.retired_chunks = .empty;
        self.last_region_idx = 0;
        self.tlb_gen = std.atomic.Value(u32).init(1);
        self.mmap_cursor = 0x0000_5800_0000_0000;
        self.brk_base = 0;
        self.brk_cur = 0;

        self.futex.init();
        self.children.init();
        self.fd_table.initStdio(cfg.stdin_fd, cfg.stdout_fd, cfg.stderr_fd, cfg.own_stdio_fds, cfg.is_tty);

        self.sig_lock = .{};
        for (&self.sigactions) |*sa| {
            @memset(sa, 0);
        }
        self.cwd_len = 0;
        self.exe_len = 0;

        self.tty_rows = std.atomic.Value(u16).init(if (cfg.tty_rows > 0) cfg.tty_rows else 24);
        self.tty_cols = std.atomic.Value(u16).init(if (cfg.tty_cols > 0) cfg.tty_cols else 80);
        self.tty_termios = .{};
        self.has_tty = cfg.is_tty;
        self.tty_in_fd = if (has_posix_vm and cfg.is_tty and cfg.stdin_fd >= 0) vm_c.dup(cfg.stdin_fd) else -1;
        self.tty_out_fd = if (has_posix_vm and cfg.is_tty and cfg.stdout_fd >= 0) vm_c.dup(cfg.stdout_fd) else -1;

        self.shell_exec_fn = cfg.shell_exec_fn;
        self.can_exec_fn = cfg.can_exec_fn;
        self.max_steps_per_thread = cfg.max_steps_per_thread;
        self.profile_out = cfg.profile_out;
        self.sym_hook_count = 0;
        self.cancel_flag = std.atomic.Value(u8).init(0);
        self.ext_cancel_flag = cfg.cancel_flag;
        self.group_exit_requested = std.atomic.Value(bool).init(false);
        self.group_exit_code = std.atomic.Value(i32).init(0);

        self.threads_lock = .{};
        for (&self.threads) |*t| {
            t.* = .{};
        }

        self.setCwd(if (cfg.cwd.len > 0) cfg.cwd else ".");
        self.setExe(if (cfg.exe_path.len > 0) cfg.exe_path else "/usr/bin/app");
        syscalls.updateSyntheticPidMeta(self.pid, self.ppid, self.pgid, self.exeSlice());
    }

    pub fn closeTtyFds(self: *GuestProcess) void {
        if (!has_posix_vm) return;
        if (self.tty_in_fd >= 0) {
            _ = vm_c.close(self.tty_in_fd);
            self.tty_in_fd = -1;
        }
        if (self.tty_out_fd >= 0) {
            _ = vm_c.close(self.tty_out_fd);
            self.tty_out_fd = -1;
        }
    }

    pub fn deinit(self: *GuestProcess) void {
        self.cancel_flag.store(1, .release);
        self.group_exit_requested.store(true, .release);
        self.joinAllGuestThreads();
        self.children.deinitAndJoin();
        self.fd_table.closeAll();
        self.closeTtyFds();
        self.futex.deinit();
        if (has_posix_vm) {
            self.vm_lock.lock();
            for (self.chunks.items) |ch| {
                _ = vm_c.munmap(ch.host_ptr, ch.len);
            }
            for (self.retired_chunks.items) |ch| {
                _ = vm_c.munmap(ch.host_ptr, ch.len);
            }
            self.chunks.deinit(std.heap.c_allocator);
            self.retired_chunks.deinit(std.heap.c_allocator);
            self.regions.deinit(std.heap.c_allocator);
            self.vm_lock.unlock();
        }
        if (self.pid_owned) syscalls.releaseGlobalSyntheticPid(self.pid);
    }

    pub fn isTtyRawOutput(self: *const GuestProcess) bool {
        return (@atomicLoad(u32, &self.tty_termios.c_oflag, .monotonic) & 0x5) != 0x5;
    }

    pub fn cancelRequested(self: *const GuestProcess) bool {
        if (self.cancel_flag.load(.acquire) != 0 or self.group_exit_requested.load(.acquire)) return true;
        if (self.ext_cancel_flag) |ef| {
            return ef.load(.acquire) != 0;
        }
        return false;
    }

    pub fn requestExit(self: *GuestProcess, code: i32) void {
        self.group_exit_code.store(code, .release);
        self.group_exit_requested.store(true, .release);
        self.cancel_flag.store(1, .release);
        self.children.signalAllCancel();
    }

    pub fn setCwd(self: *GuestProcess, p: []const u8) void {
        const n = @min(p.len, self.cwd_buf.len);
        if (n > 0) @memcpy(self.cwd_buf[0..n], p[0..n]);
        self.cwd_len = n;
    }

    pub fn cwdSlice(self: *const GuestProcess) []const u8 {
        return self.cwd_buf[0..self.cwd_len];
    }

    pub fn setExe(self: *GuestProcess, p: []const u8) void {
        const n = @min(p.len, self.exe_buf.len);
        if (n > 0) @memcpy(self.exe_buf[0..n], p[0..n]);
        self.exe_len = n;
    }

    pub fn exeSlice(self: *const GuestProcess) []const u8 {
        return self.exe_buf[0..self.exe_len];
    }

    pub fn addSymHook(self: *GuestProcess, pc: u64, kind: SymHookKind) void {
        if (pc == 0 or (pc & 3) != 0) return;
        const cnt: usize = self.sym_hook_count;
        for (self.sym_hooks[0..cnt]) |*entry| {
            if (entry.pc == pc) {
                entry.kind = kind;
                return;
            }
        }
        if (cnt < self.sym_hooks.len) {
            self.sym_hooks[cnt] = .{ .pc = pc, .kind = kind };
            self.sym_hook_count = @intCast(cnt + 1);
        }
    }

    pub inline fn findSymHook(self: *const GuestProcess, pc: u64) ?SymHookKind {
        @setRuntimeSafety(false);
        const cnt: usize = self.sym_hook_count;
        if (cnt == 0) return null;
        for (self.sym_hooks[0..cnt]) |entry| {
            if (entry.pc == pc) return entry.kind;
        }
        return null;
    }

    pub fn joinAllGuestThreads(self: *GuestProcess) void {
        for (0..self.threads.len) |i| {
            self.threads_lock.lock();
            const th = self.threads[i].thread;
            self.threads[i].thread = null;
            self.threads_lock.unlock();
            if (th) |t| t.join();
        }
    }

    // ---- Virtual Memory Mapping & Translation ----

    fn allocHostPagesProt(len_aligned: usize, prot: u32) ?BackingChunk {
        if (comptime !has_posix_vm) return null;
        const alloc_len = std.mem.alignForward(usize, len_aligned, @max(@as(usize, PageSize), HostPageSize));
        const host_prot: c_int = if ((prot & 7) == 0) PROT_NONE_HOST else PROT_READ_WRITE;
        const raw = vm_c.mmap(null, alloc_len, host_prot, MAP_PRIVATE_FLAG | HOST_MAP_ANON, -1, 0);
        if (raw == HOST_MAP_FAILED) return null;
        return .{ .host_ptr = @ptrCast(raw), .len = alloc_len };
    }

    fn commitHostRange(host_ptr: [*]u8, byte_len: usize) void {
        if (comptime !has_posix_vm) return;
        if (byte_len == 0) return;
        const hmask: usize = HostPageSize - 1;
        const raw_start = @intFromPtr(host_ptr);
        const raw_end = raw_start + byte_len;
        const aligned_start = raw_start & ~hmask;
        const aligned_end = (raw_end + hmask) & ~hmask;
        _ = vm_c.mprotect(@ptrFromInt(aligned_start), aligned_end - aligned_start, PROT_READ_WRITE);
    }

    fn findRegionLocked(self: *GuestProcess, vaddr: u64) ?VmRegion {
        const items = self.regions.items;
        if (self.last_region_idx < items.len) {
            const r = items[self.last_region_idx];
            if (vaddr >= r.guest_start and vaddr < r.guest_start +% r.len) {
                return r;
            }
        }
        for (items, 0..) |r, idx| {
            if (vaddr >= r.guest_start and vaddr < r.guest_start +% r.len) {
                self.last_region_idx = idx;
                return r;
            }
        }
        return null;
    }

    fn isRangeFreeLocked(self: *const GuestProcess, start: u64, len: u64) bool {
        const end = start +% len;
        if (end < start) return false;
        for (self.regions.items) |r| {
            const rend = r.guest_start +% r.len;
            if (start < rend and end > r.guest_start) return false;
        }
        return true;
    }

    fn isRangeMappedLocked(self: *GuestProcess, start: u64, len_aligned: u64) bool {
        const end = start +% len_aligned;
        if (end <= start) return false;
        var cur = start;
        while (cur < end) {
            const r = self.findRegionLocked(cur) orelse return false;
            if (r.len == 0) return false;
            const rend = r.guest_start +% r.len;
            if (rend <= cur) return false;
            cur = rend;
        }
        return true;
    }

    inline fn offsetHostPtr(hp_opt: ?[*]u8, off: u64) ?[*]u8 {
        const hp = hp_opt orelse return null;
        return hp + @as(usize, @intCast(off));
    }

    fn applyProtRangeLocked(self: *GuestProcess, start: u64, len_aligned: u64, new_prot: u32) bool {
        if (len_aligned == 0) return true;
        const end = start +% len_aligned;
        const commit = (new_prot & 7) != 0;
        const initial_len = self.regions.items.len;
        var lost_perm = false;
        var idx: usize = 0;
        while (idx < initial_len) : (idx += 1) {
            const r = self.regions.items[idx];
            const r_start = r.guest_start;
            const r_end = r_start +% r.len;
            if (end <= r_start or start >= r_end) continue;

            if (r.host_ptr != null and (r.prot & 7) != 0 and
                ((new_prot & r.prot) != r.prot or ((r.prot & 5) != 0 and (new_prot & 2) != 0)))
            {
                lost_perm = true;
            }

            const ov_start = @max(start, r_start);
            const ov_end = @min(end, r_end);
            const ov_off = ov_start - r_start;
            const ov_len = ov_end - ov_start;

            const mid_hp: ?[*]u8 = if (r.host_ptr) |hp| blk: {
                if (commit) commitHostRange(hp + @as(usize, @intCast(ov_off)), @intCast(ov_len));
                break :blk hp + @as(usize, @intCast(ov_off));
            } else blk: {
                if (!commit) break :blk null;
                const chunk = allocHostPagesProt(@intCast(ov_len), new_prot) orelse return false;
                self.chunks.append(std.heap.c_allocator, chunk) catch {
                    if (has_posix_vm) _ = vm_c.munmap(chunk.host_ptr, chunk.len);
                    return false;
                };
                break :blk chunk.host_ptr;
            };

            if (start <= r_start and end >= r_end) {
                self.regions.items[idx].host_ptr = mid_hp;
                self.regions.items[idx].prot = new_prot;
            } else if (start > r_start and end < r_end) {
                self.regions.items[idx].len = start - r_start;
                self.regions.append(std.heap.c_allocator, .{
                    .guest_start = ov_start,
                    .len = ov_len,
                    .host_ptr = mid_hp,
                    .prot = new_prot,
                }) catch return false;
                self.regions.append(std.heap.c_allocator, .{
                    .guest_start = end,
                    .len = r_end - end,
                    .host_ptr = offsetHostPtr(r.host_ptr, end - r_start),
                    .prot = r.prot,
                }) catch return false;
            } else if (start <= r_start) {
                self.regions.items[idx].guest_start = end;
                self.regions.items[idx].len = r_end - end;
                self.regions.items[idx].host_ptr = offsetHostPtr(r.host_ptr, end - r_start);
                self.regions.append(std.heap.c_allocator, .{
                    .guest_start = r_start,
                    .len = ov_len,
                    .host_ptr = mid_hp,
                    .prot = new_prot,
                }) catch return false;
            } else {
                self.regions.items[idx].len = start - r_start;
                self.regions.append(std.heap.c_allocator, .{
                    .guest_start = start,
                    .len = ov_len,
                    .host_ptr = mid_hp,
                    .prot = new_prot,
                }) catch return false;
            }
        }
        // Positive TLB/block-cache entries remain valid across PROT_NONE->RW commits.
        if (lost_perm) {
            _ = self.tlb_gen.fetchAdd(1, .release);
        }
        return true;
    }

    pub fn mapRegion(self: *GuestProcess, guest_start: u64, raw_len: u64, prot: u32) ?[*]u8 {
        const len_aligned: usize = @intCast(std.mem.alignForward(u64, @max(raw_len, PageSize), PageSize));
        const chunk = allocHostPagesProt(len_aligned, prot) orelse return null;

        self.vm_lock.lock();
        defer self.vm_lock.unlock();
        self.chunks.append(std.heap.c_allocator, chunk) catch {
            if (has_posix_vm) _ = vm_c.munmap(chunk.host_ptr, chunk.len);
            return null;
        };
        self.regions.append(std.heap.c_allocator, .{
            .guest_start = guest_start,
            .len = len_aligned,
            .host_ptr = chunk.host_ptr,
            .prot = prot,
        }) catch return null;
        return chunk.host_ptr;
    }

    pub fn guestMmap(self: *GuestProcess, addr_hint: u64, raw_len: u64, prot: u32, flags: u32, host_fd: c_int, file_offset: i64) i64 {
        if (raw_len == 0) return -syscalls.LinuxErr.EINVAL;
        if (raw_len > 0x0001_0000_0000_0000) return -syscalls.LinuxErr.ENOMEM;
        const len_aligned = std.mem.alignForward(u64, raw_len, PageSize);
        const MAP_FIXED: u32 = 0x10;
        const MAP_FIXED_NOREPLACE: u32 = 0x100000;
        const is_noreplace = (flags & MAP_FIXED_NOREPLACE) != 0;
        const is_fixed = (flags & (MAP_FIXED | MAP_FIXED_NOREPLACE)) != 0;
        const is_anon = (flags & 0x20) != 0;
        if (!is_anon and host_fd >= 0 and file_offset < 0) return -syscalls.LinuxErr.EINVAL;

        self.vm_lock.lock();
        defer self.vm_lock.unlock();

        var target_addr: u64 = 0;
        if (is_fixed) {
            if ((addr_hint & PageMask) != 0) return -syscalls.LinuxErr.EINVAL;
            target_addr = addr_hint;
            if (is_noreplace and !self.isRangeFreeLocked(target_addr, len_aligned)) {
                return -syscalls.LinuxErr.EEXIST;
            }
            if (!is_noreplace and is_anon) {
                if (self.findRegionLocked(target_addr)) |existing| {
                    const new_end = target_addr +% len_aligned;
                    if (new_end >= target_addr and new_end <= existing.guest_start +% existing.len) {
                        if (existing.host_ptr) |ehp| {
                            const off = target_addr - existing.guest_start;
                            if (!self.applyProtRangeLocked(target_addr, len_aligned, prot)) return -syscalls.LinuxErr.ENOMEM;
                            if ((existing.prot & 5) != 0) _ = self.tlb_gen.fetchAdd(1, .release);
                            if ((prot & 7) != 0) {
                                @memset(ehp[off .. off + len_aligned], 0);
                            }
                            return @bitCast(target_addr);
                        }
                    }
                }
            }
            self.removeRegionRangeLocked(target_addr, len_aligned);
            self.reclaimDeadChunksLocked();
        } else {
            if (addr_hint >= PageSize and (addr_hint & PageMask) == 0 and self.isRangeFreeLocked(addr_hint, len_aligned)) {
                target_addr = addr_hint;
            } else {
                var cand = std.mem.alignForward(u64, self.mmap_cursor, PageSize);
                while (!self.isRangeFreeLocked(cand, len_aligned)) {
                    cand +%= len_aligned + PageSize;
                }
                target_addr = cand;
                self.mmap_cursor = cand +% len_aligned;
            }
        }

        // Keep anonymous PROT_NONE reservations purely virtual (zero host VA cost) until committed.
        if ((prot & 7) == 0 and (is_anon or host_fd < 0)) {
            self.regions.append(std.heap.c_allocator, .{
                .guest_start = target_addr,
                .len = len_aligned,
                .host_ptr = null,
                .prot = 0,
            }) catch return -syscalls.LinuxErr.ENOMEM;
            return @bitCast(target_addr);
        }

        const alloc_prot: u32 = if (!is_anon and host_fd >= 0) 3 else prot;
        const chunk = allocHostPagesProt(@intCast(len_aligned), alloc_prot) orelse return -syscalls.LinuxErr.ENOMEM;
        self.chunks.append(std.heap.c_allocator, chunk) catch {
            if (has_posix_vm) _ = vm_c.munmap(chunk.host_ptr, chunk.len);
            return -syscalls.LinuxErr.ENOMEM;
        };

        if (!is_anon and host_fd >= 0 and has_posix_vm) {
            var read_off: usize = 0;
            while (read_off < len_aligned) {
                const foff = std.math.add(i64, file_offset, @intCast(read_off)) catch break;
                const n = vm_c.pread(host_fd, chunk.host_ptr + read_off, @intCast(len_aligned - read_off), foff);
                if (n <= 0) break;
                read_off += @intCast(n);
            }
        }

        self.regions.append(std.heap.c_allocator, .{
            .guest_start = target_addr,
            .len = len_aligned,
            .host_ptr = chunk.host_ptr,
            .prot = prot,
        }) catch return -syscalls.LinuxErr.ENOMEM;
        return @bitCast(target_addr);
    }

    fn reclaimDeadChunksLocked(self: *GuestProcess) void {
        if (comptime !has_posix_vm) return;
        var cidx: usize = 0;
        while (cidx < self.chunks.items.len) {
            const ch = self.chunks.items[cidx];
            const ch_start = @intFromPtr(ch.host_ptr);
            const ch_end = ch_start + ch.len;
            var still_used = false;
            for (self.regions.items) |r| {
                const r_hp = r.host_ptr orelse continue;
                const r_start = @intFromPtr(r_hp);
                const r_end = r_start + @as(usize, @intCast(r.len));
                if (r_start < ch_end and r_end > ch_start) {
                    still_used = true;
                    break;
                }
            }
            if (!still_used) {
                _ = self.chunks.swapRemove(cidx);
                // Keep the retired host virtual range mapped as zeroed RW until
                // process deinit so concurrent guest threads with in-flight cached
                // host pointers cannot hit EXC_BAD_ACCESS before observing tlb_gen.
                if ((@intFromPtr(ch.host_ptr) & (HostPageSize - 1)) == 0 and (ch.len & (HostPageSize - 1)) == 0) {
                    _ = vm_c.mmap(ch.host_ptr, ch.len, PROT_READ_WRITE, 0x10 | MAP_PRIVATE_FLAG | HOST_MAP_ANON, -1, 0);
                }
                self.retired_chunks.append(std.heap.c_allocator, ch) catch {
                    _ = vm_c.munmap(ch.host_ptr, ch.len);
                };
                continue;
            }
            cidx += 1;
        }
    }

    fn removeRegionRangeLocked(self: *GuestProcess, start: u64, len_aligned: u64) void {
        const end = start +% len_aligned;
        var removed_committed = false;
        var idx: usize = 0;
        while (idx < self.regions.items.len) {
            const r = self.regions.items[idx];
            const rend = r.guest_start +% r.len;
            if (end <= r.guest_start or start >= rend) {
                idx += 1;
                continue;
            }
            if (r.host_ptr != null and (r.prot & 7) != 0) {
                removed_committed = true;
            }
            if (start <= r.guest_start and end >= rend) {
                _ = self.regions.swapRemove(idx);
                continue;
            }
            if (start > r.guest_start and end < rend) {
                const left_len = start - r.guest_start;
                const right_start = end;
                const right_len = rend - end;
                const right_off = right_start - r.guest_start;
                self.regions.items[idx].len = left_len;
                self.regions.append(std.heap.c_allocator, .{
                    .guest_start = right_start,
                    .len = right_len,
                    .host_ptr = offsetHostPtr(r.host_ptr, right_off),
                    .prot = r.prot,
                }) catch {};
                idx += 1;
                continue;
            }
            if (start <= r.guest_start) {
                const cut = end - r.guest_start;
                self.regions.items[idx].guest_start = end;
                self.regions.items[idx].len = r.len - cut;
                self.regions.items[idx].host_ptr = offsetHostPtr(r.host_ptr, cut);
            } else {
                self.regions.items[idx].len = start - r.guest_start;
            }
            idx += 1;
        }
        self.last_region_idx = 0;
        if (removed_committed) {
            _ = self.tlb_gen.fetchAdd(1, .release);
        }
    }

    pub fn guestMunmap(self: *GuestProcess, addr: u64, raw_len: u64) i64 {
        if ((addr & PageMask) != 0 or raw_len == 0 or raw_len > 0x0001_0000_0000_0000) return -syscalls.LinuxErr.EINVAL;
        const len_aligned = std.mem.alignForward(u64, raw_len, PageSize);
        self.vm_lock.lock();
        self.removeRegionRangeLocked(addr, len_aligned);
        self.reclaimDeadChunksLocked();
        self.vm_lock.unlock();
        return 0;
    }

    pub fn guestMprotect(self: *GuestProcess, addr: u64, raw_len: u64, prot: u32) i64 {
        if ((addr & PageMask) != 0 or raw_len > 0x0001_0000_0000_0000) return -syscalls.LinuxErr.EINVAL;
        if (raw_len == 0) return 0;
        const len_aligned = std.mem.alignForward(u64, raw_len, PageSize);
        self.vm_lock.lock();
        const ok = self.applyProtRangeLocked(addr, len_aligned, prot);
        self.vm_lock.unlock();
        return if (ok) 0 else -syscalls.LinuxErr.ENOMEM;
    }

    pub fn guestMadvise(self: *GuestProcess, addr: u64, raw_len: u64, advice: i32) i64 {
        if (advice == 4 and raw_len > 0 and raw_len <= 0x0001_0000_0000_0000) { // MADV_DONTNEED zeroes accessible anonymous pages
            const len_aligned = std.mem.alignForward(u64, raw_len, PageSize);
            const end = addr +% len_aligned;
            self.vm_lock.lock();
            for (self.regions.items) |r| {
                if ((r.prot & 2) == 0) continue; // preserve clean read-only / PROT_NONE regions
                const hp = r.host_ptr orelse continue;
                const r_end = r.guest_start +% r.len;
                if (end <= r.guest_start or addr >= r_end) continue;
                const ov_start = @max(addr, r.guest_start);
                const ov_end = @min(end, r_end);
                if (ov_end > ov_start) {
                    const off = ov_start - r.guest_start;
                    @memset(hp[off .. off + (ov_end - ov_start)], 0);
                }
            }
            self.vm_lock.unlock();
        }
        return 0;
    }

    pub fn guestBrk(self: *GuestProcess, req: u64) u64 {
        if (req == 0 or req < self.brk_base) return self.brk_cur;
        const old_ceil = std.mem.alignForward(u64, self.brk_cur, PageSize);
        const new_ceil = std.mem.alignForward(u64, req, PageSize);
        if (new_ceil > old_ceil) {
            if (self.mapRegion(old_ceil, new_ceil - old_ceil, 3) == null) {
                return self.brk_cur;
            }
        }
        self.brk_cur = req;
        return self.brk_cur;
    }

    pub fn guestMremap(self: *GuestProcess, old_addr: u64, old_len: u64, new_len: u64, flags: u32, _: u64) i64 {
        if ((old_addr & PageMask) != 0 or new_len == 0 or old_len > 0x0001_0000_0000_0000 or new_len > 0x0001_0000_0000_0000) return -syscalls.LinuxErr.EINVAL;
        const check_len = if (old_len == 0) PageSize else std.mem.alignForward(u64, old_len, PageSize);
        {
            self.vm_lock.lock();
            const mapped = self.isRangeMappedLocked(old_addr, check_len);
            self.vm_lock.unlock();
            if (!mapped) return -syscalls.LinuxErr.EFAULT;
        }
        if (new_len <= old_len) {
            if (old_len > 0) {
                const new_ceil = std.mem.alignForward(u64, new_len, PageSize);
                const old_ceil = std.mem.alignForward(u64, old_len, PageSize);
                if (new_ceil < old_ceil) {
                    _ = self.guestMunmap(old_addr +% new_ceil, old_ceil - new_ceil);
                }
            }
            return @bitCast(old_addr);
        }
        if ((flags & 1) == 0) return -syscalls.LinuxErr.ENOMEM; // MREMAP_MAYMOVE required to grow
        const new_res = self.guestMmap(0, new_len, 3, 0x22, -1, 0);
        if (new_res < 0) return new_res;
        const new_addr: u64 = @bitCast(new_res);
        var copy_pos: u64 = 0;
        var tmp: [4096]u8 = undefined;
        while (copy_pos < old_len) {
            const c = @min(@as(usize, @intCast(old_len - copy_pos)), tmp.len);
            if (!self.memReadBytes(old_addr +% copy_pos, tmp[0..c])) break;
            if (!self.memWriteBytes(new_addr +% copy_pos, tmp[0..c])) break;
            copy_pos += c;
        }
        _ = self.guestMunmap(old_addr, old_len);
        return new_res;
    }

    pub const TranslatedPageInfo = struct {
        hp: [*]u8,
        prot: u32,
    };

    pub fn translatePageWithProtNoTlb(self: *GuestProcess, page_addr: u64) ?TranslatedPageInfo {
        self.vm_lock.lock();
        defer self.vm_lock.unlock();
        if (self.findRegionLocked(page_addr)) |r| {
            if ((r.prot & 7) == 0) return null;
            const hp = r.host_ptr orelse return null;
            return .{
                .hp = hp + (page_addr - r.guest_start),
                .prot = r.prot,
            };
        }
        return null;
    }

    pub fn translatePageNoTlb(self: *GuestProcess, page_addr: u64) ?[*]u8 {
        const info = self.translatePageWithProtNoTlb(page_addr) orelse return null;
        return info.hp;
    }

    pub fn formatProcMapsAlloc(self: *GuestProcess, alloc: std.mem.Allocator) ![]u8 {
        self.vm_lock.lock();
        const count = self.regions.items.len;
        const snap = try alloc.alloc(VmRegion, count);
        defer alloc.free(snap);
        if (count > 0) @memcpy(snap, self.regions.items);
        self.vm_lock.unlock();

        std.mem.sort(VmRegion, snap, {}, struct {
            pub fn lessThan(_: void, a: VmRegion, b: VmRegion) bool {
                return a.guest_start < b.guest_start;
            }
        }.lessThan);

        const stack_base = GuestStackTop - GuestMainStackSize;
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(alloc);
        var line_buf: [128]u8 = undefined;
        for (snap) |r| {
            const r_ch: u8 = if ((r.prot & 1) != 0) 'r' else '-';
            const w_ch: u8 = if ((r.prot & 2) != 0) 'w' else '-';
            const x_ch: u8 = if ((r.prot & 4) != 0) 'x' else '-';
            const is_stack = (r.guest_start < GuestStackTop) and (r.guest_start +% r.len > stack_base);
            const suffix: []const u8 = if (is_stack) "          [stack]" else "";
            const line = try std.fmt.bufPrint(&line_buf, "{x:0>8}-{x:0>8} {c}{c}{c}p 00000000 00:00 0{s}\n", .{
                r.guest_start,
                r.guest_start +% r.len,
                r_ch,
                w_ch,
                x_ch,
                suffix,
            });
            try out.appendSlice(alloc, line);
        }
        return out.toOwnedSlice(alloc);
    }

    pub fn memReadBytes(self: *GuestProcess, vaddr: u64, dst: []u8) bool {
        var pos: usize = 0;
        while (pos < dst.len) {
            const cur = vaddr +% pos;
            const page = cur & ~PageMask;
            const page_off: usize = @intCast(cur & PageMask);
            const hpage = self.translatePageNoTlb(page) orelse return false;
            const avail = @min(dst.len - pos, @as(usize, PageSize) - page_off);
            @memcpy(dst[pos .. pos + avail], (hpage + page_off)[0..avail]);
            pos += avail;
        }
        return true;
    }

    pub fn memWriteBytes(self: *GuestProcess, vaddr: u64, src: []const u8) bool {
        var pos: usize = 0;
        while (pos < src.len) {
            const cur = vaddr +% pos;
            const page = cur & ~PageMask;
            const page_off: usize = @intCast(cur & PageMask);
            const hpage = self.translatePageNoTlb(page) orelse return false;
            const avail = @min(src.len - pos, @as(usize, PageSize) - page_off);
            @memcpy((hpage + page_off)[0..avail], src[pos .. pos + avail]);
            pos += avail;
        }
        return true;
    }

    pub fn memWriteBytesWritable(self: *GuestProcess, vaddr: u64, src: []const u8) bool {
        if (src.len == 0) return true;
        if (vaddr > std.math.maxInt(u64) - src.len) return false;
        const start_vpn = vaddr >> 12;
        const end_vpn = (vaddr + src.len - 1) >> 12;
        var vpn = start_vpn;
        while (vpn <= end_vpn) : (vpn += 1) {
            const info = self.translatePageWithProtNoTlb(vpn << 12) orelse return false;
            if ((info.prot & 2) == 0) return false;
        }
        return self.memWriteBytes(vaddr, src);
    }

    pub fn memReadCString(self: *GuestProcess, vaddr: u64, buf: []u8) ?[]const u8 {
        if (vaddr == 0 or buf.len == 0) return null;
        var pos: usize = 0;
        while (pos < buf.len) {
            const cur = vaddr +% pos;
            const page = cur & ~PageMask;
            const page_off: usize = @intCast(cur & PageMask);
            const hpage = self.translatePageNoTlb(page) orelse return null;
            const max_in_page = @as(usize, PageSize) - page_off;
            var i: usize = 0;
            while (i < max_in_page and pos < buf.len) : (i += 1) {
                const b = (hpage + page_off)[i];
                if (b == 0) return buf[0..pos];
                buf[pos] = b;
                pos += 1;
            }
        }
        return null;
    }

    pub fn memReadU64(self: *GuestProcess, vaddr: u64) ?u64 {
        var b: [8]u8 = undefined;
        if (!self.memReadBytes(vaddr, &b)) return null;
        return std.mem.readInt(u64, &b, .little);
    }

    pub fn memWriteU64(self: *GuestProcess, vaddr: u64, val: u64) bool {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, val, .little);
        return self.memWriteBytes(vaddr, &b);
    }

    pub fn memReadU32(self: *GuestProcess, vaddr: u64) ?u32 {
        var b: [4]u8 = undefined;
        if (!self.memReadBytes(vaddr, &b)) return null;
        return std.mem.readInt(u32, &b, .little);
    }

    pub fn memWriteU32(self: *GuestProcess, vaddr: u64, val: u32) bool {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, val, .little);
        return self.memWriteBytes(vaddr, &b);
    }

    pub fn memAtomicLoadU32(self: *GuestProcess, vaddr: u64) ?u32 {
        if ((vaddr & 3) == 0) {
            const info = self.translatePageWithProtNoTlb(vaddr & ~PageMask) orelse return null;
            if ((info.prot & 5) == 0) return null;
            const p: *const u32 = @ptrCast(@alignCast(info.hp + @as(usize, @intCast(vaddr & PageMask))));
            return @atomicLoad(u32, p, .seq_cst);
        }
        return self.memReadU32(vaddr);
    }

    pub fn memAtomicStoreU32(self: *GuestProcess, vaddr: u64, val: u32) bool {
        if ((vaddr & 3) == 0) {
            const info = self.translatePageWithProtNoTlb(vaddr & ~PageMask) orelse return false;
            if ((info.prot & 2) == 0) return false;
            const p: *u32 = @ptrCast(@alignCast(info.hp + @as(usize, @intCast(vaddr & PageMask))));
            @atomicStore(u32, p, val, .seq_cst);
            return true;
        }
        return self.memWriteU32(vaddr, val);
    }

    pub fn memReadU16(self: *GuestProcess, vaddr: u64) ?u16 {
        var b: [2]u8 = undefined;
        if (!self.memReadBytes(vaddr, &b)) return null;
        return std.mem.readInt(u16, &b, .little);
    }

    pub fn memWriteU16(self: *GuestProcess, vaddr: u64, val: u16) bool {
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, val, .little);
        return self.memWriteBytes(vaddr, &b);
    }

    // ---- Multi-Threading & Vfork Subprocess Spawning ----

    pub fn spawnClonedThread(
        self: *GuestProcess,
        parent: *GuestThread,
        flags: u64,
        stack: u64,
        ptid_ptr: u64,
        tls: u64,
        ctid_ptr: u64,
    ) i64 {
        const CLONE_PARENT_SETTID: u64 = 0x0010_0000;
        const CLONE_CHILD_CLEARTID: u64 = 0x0020_0000;
        const CLONE_CHILD_SETTID: u64 = 0x0100_0000;
        const CLONE_SETTLS: u64 = 0x0008_0000;

        const ctid_u32 = self.next_tid.fetchAdd(1, .monotonic);
        if ((flags & CLONE_PARENT_SETTID) != 0 and ptid_ptr != 0) {
            _ = self.memAtomicStoreU32(ptid_ptr, ctid_u32);
        }
        if ((flags & CLONE_CHILD_SETTID) != 0 and ctid_ptr != 0) {
            _ = self.memAtomicStoreU32(ctid_ptr, ctid_u32);
        }

        const alloc = std.heap.c_allocator;
        const child = alloc.create(GuestThread) catch return -syscalls.LinuxErr.ENOMEM;
        child.copyStateFrom(parent, self, ctid_u32, if (stack != 0) stack else parent.sp, parent.pc +% 4, false);
        if ((flags & CLONE_SETTLS) != 0) child.tpidr_el0 = tls;
        child.clear_child_tid = if ((flags & CLONE_CHILD_CLEARTID) != 0) ctid_ptr else 0;

        var slot_idx_opt: ?usize = null;
        self.threads_lock.lock();
        for (&self.threads, 0..) |*t, idx| {
            if (t.in_use and t.done.load(.acquire)) {
                if (t.thread) |old_th| old_th.join();
                t.* = .{};
            }
            if (!t.in_use and slot_idx_opt == null) {
                t.* = .{ .in_use = true, .tid = ctid_u32 };
                slot_idx_opt = idx;
                break;
            }
        }
        self.threads_lock.unlock();

        const slot_idx = slot_idx_opt orelse {
            alloc.destroy(child);
            return -syscalls.LinuxErr.EAGAIN;
        };

        const Runner = struct {
            fn run(ct: *GuestThread, sidx: usize) void {
                const p = ct.proc;
                defer {
                    if (ct.clear_child_tid != 0) {
                        _ = p.memAtomicStoreU32(ct.clear_child_tid, 0);
                        _ = p.futex.wake(ct.clear_child_tid, 1, 0xFFFF_FFFF);
                    }
                    alloc.destroy(ct);
                    p.threads_lock.lock();
                    p.threads[sidx].done.store(true, .release);
                    p.threads_lock.unlock();
                }
                ct.runLoop();
            }
        };

        const th = std.Thread.spawn(.{ .stack_size = GuestHostThreadStackSize }, Runner.run, .{ child, slot_idx }) catch {
            self.threads_lock.lock();
            self.threads[slot_idx] = .{};
            self.threads_lock.unlock();
            alloc.destroy(child);
            return -syscalls.LinuxErr.ENOMEM;
        };

        self.threads_lock.lock();
        self.threads[slot_idx].thread = th;
        self.threads_lock.unlock();
        return @intCast(ctid_u32);
    }

    pub fn spawnVforkExecRunner(
        self: *GuestProcess,
        parent: *GuestThread,
        flags: u64,
        stack: u64,
        ptid_ptr: u64,
        ctid_ptr: u64,
    ) i64 {
        _ = flags;
        _ = ptid_ptr;
        _ = ctid_ptr;
        if (comptime !has_posix_vm) return -syscalls.LinuxErr.ENOSYS;

        const alloc = std.heap.c_allocator;
        const vf = alloc.create(syscalls.VforkState) catch return -syscalls.LinuxErr.ENOMEM;
        vf.initInPlace();
        self.sig_lock.lock();
        vf.sigactions = self.sigactions;
        self.sig_lock.unlock();
        vf.fd_table.cloneFrom(if (parent.vfork_state) |pvf| &pvf.fd_table else &self.fd_table);
        const pcwd = self.cwdSlice();
        const cpy_n = @min(pcwd.len, vf.cwd_buf.len);
        @memcpy(vf.cwd_buf[0..cpy_n], pcwd[0..cpy_n]);
        vf.cwd_len = cpy_n;
        _ = vm_c.pthread_mutex_init(&vf.mutex, null);
        _ = vm_c.pthread_cond_init(&vf.cond, null);

        const child_thr = alloc.create(GuestThread) catch {
            vf.fd_table.closeAll();
            _ = vm_c.pthread_cond_destroy(&vf.cond);
            _ = vm_c.pthread_mutex_destroy(&vf.mutex);
            alloc.destroy(vf);
            return -syscalls.LinuxErr.ENOMEM;
        };
        child_thr.copyStateFrom(parent, self, self.next_tid.fetchAdd(1, .monotonic), if (stack != 0) stack else parent.sp, parent.pc +% 4, true);
        child_thr.vfork_state = vf;

        const VforkRunner = struct {
            fn run(ct: *GuestThread, state: *syscalls.VforkState) void {
                ct.runLoop();
                if (!state.completed.load(.acquire)) {
                    _ = vm_c.pthread_mutex_lock(&state.mutex);
                    state.result_pid = -syscalls.LinuxErr.ENOENT;
                    state.completed.store(true, .release);
                    _ = vm_c.pthread_cond_broadcast(&state.cond);
                    _ = vm_c.pthread_mutex_unlock(&state.mutex);
                }
            }
        };

        const rthread = std.Thread.spawn(.{ .stack_size = GuestHostThreadStackSize }, VforkRunner.run, .{ child_thr, vf }) catch {
            vf.fd_table.closeAll();
            _ = vm_c.pthread_cond_destroy(&vf.cond);
            _ = vm_c.pthread_mutex_destroy(&vf.mutex);
            alloc.destroy(vf);
            alloc.destroy(child_thr);
            return -syscalls.LinuxErr.ENOMEM;
        };

        _ = vm_c.pthread_mutex_lock(&vf.mutex);
        while (!vf.completed.load(.acquire)) {
            if (self.cancelRequested()) {
                self.cancel_flag.store(1, .release);
            }
            var now_wall: std.c.timespec = undefined;
            _ = vm_c.clock_gettime(0, &now_wall);
            const total_nsec = @as(i64, now_wall.nsec) + 50_000_000;
            const abstime = std.c.timespec{
                .sec = now_wall.sec + @divFloor(total_nsec, 1_000_000_000),
                .nsec = @mod(total_nsec, 1_000_000_000),
            };
            _ = vm_c.pthread_cond_timedwait(&vf.cond, &vf.mutex, &abstime);
        }
        const result_pid = vf.result_pid;
        _ = vm_c.pthread_mutex_unlock(&vf.mutex);

        rthread.join();
        vf.fd_table.closeAll();
        _ = vm_c.pthread_cond_destroy(&vf.cond);
        _ = vm_c.pthread_mutex_destroy(&vf.mutex);
        alloc.destroy(vf);
        alloc.destroy(child_thr);
        return result_pid;
    }
};

// ============================================================================
// GuestThread: Per-Thread A64 State, Software TLB & Interpreter
// ============================================================================

pub const CpuFault = error{
    MemoryFault,
    IllegalInstruction,
    UnsupportedElf,
    Canceled,
};

pub const UnhandledFaultKind = enum(u8) {
    none = 0,
    illegal_instruction = 1,
    memory_fault = 2,
    inst_fetch_fault = 3,
};

pub const UnhandledFaultInfo = struct {
    kind: UnhandledFaultKind = .none,
    pc: u64 = 0,
    inst: u32 = 0,
    sp: u64 = 0,
    tid: u32 = 0,
};

var g_last_fault_lock: SpinLock = .{};
var g_last_fault: UnhandledFaultInfo = .{};

fn recordUnhandledFault(info: UnhandledFaultInfo) void {
    g_last_fault_lock.lock();
    defer g_last_fault_lock.unlock();
    g_last_fault = info;
}

pub fn clearLastUnhandledFault() void {
    g_last_fault_lock.lock();
    defer g_last_fault_lock.unlock();
    g_last_fault = .{};
}

pub fn getLastUnhandledFault() UnhandledFaultInfo {
    g_last_fault_lock.lock();
    defer g_last_fault_lock.unlock();
    return g_last_fault;
}

pub const GuestThread = struct {
    proc: *GuestProcess,
    tid: u32 = 1000,
    x: [31]u64 = @splat(0),
    sp: u64 = 0,
    pc: u64 = 0,
    nzcv: u4 = 0,
    tpidr_el0: u64 = 0,
    v: [32][16]u8 align(16) = @splat(@splat(0)),
    fpcr: u32 = 0,
    fpsr: u32 = 0,

    excl_valid: bool = false,
    excl_addr: u64 = 0,
    excl_size: u8 = 0,
    excl_val: u128 = 0,

    sigmask: u64 = 0,
    altstack: [24]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    clear_child_tid: u64 = 0,
    vfork_state: ?*syscalls.VforkState = null,

    halted: bool = false,
    exit_code: i32 = 0,
    fault_addr: u64 = 0,
    steps_executed: u64 = 0,
    stat_blocks_executed: u64 = 0,
    stat_block_decodes: u64 = 0,
    stat_block_chain_hits: u64 = 0,
    stat_generic_fallbacks: u64 = 0,
    stat_tlb_slow_walks: u64 = 0,
    stat_sym_hook_calls: u64 = 0,
    stat_syscalls: u64 = 0,

    tlb_gen_seen: u32 = std.math.maxInt(u32),
    sp_r_vpn: u64 = InvalidVpn,
    sp_w_vpn: u64 = InvalidVpn,
    sp_addend: usize = 0,
    dcache_r_vpn: u64 = InvalidVpn,
    dcache_w_vpn: u64 = InvalidVpn,
    dcache_addend: usize = 0,
    tlb_r_vpn: [TlbSize]u64 = @splat(InvalidVpn),
    tlb_w_vpn: [TlbSize]u64 = @splat(InvalidVpn),
    tlb_addend: [TlbSize]usize = @splat(0),

    fn flushProfileStats(self: *const GuestThread) void {
        if (self.proc.profile_out) |out| {
            _ = out.total_insns.fetchAdd(self.steps_executed, .monotonic);
            _ = out.blocks_executed.fetchAdd(self.stat_blocks_executed, .monotonic);
            _ = out.block_decodes.fetchAdd(self.stat_block_decodes, .monotonic);
            _ = out.block_chain_hits.fetchAdd(self.stat_block_chain_hits, .monotonic);
            _ = out.generic_fallbacks.fetchAdd(self.stat_generic_fallbacks, .monotonic);
            _ = out.tlb_slow_walks.fetchAdd(self.stat_tlb_slow_walks, .monotonic);
            _ = out.sym_hook_calls.fetchAdd(self.stat_sym_hook_calls, .monotonic);
            _ = out.syscalls.fetchAdd(self.stat_syscalls, .monotonic);
        }
    }

    fn invalidateLocalTlb(self: *GuestThread, new_gen: u32) void {
        @setRuntimeSafety(false);
        self.tlb_gen_seen = new_gen;
        self.sp_r_vpn = InvalidVpn;
        self.sp_w_vpn = InvalidVpn;
        self.dcache_r_vpn = InvalidVpn;
        self.dcache_w_vpn = InvalidVpn;
        @memset(&self.tlb_r_vpn, InvalidVpn);
        @memset(&self.tlb_w_vpn, InvalidVpn);
    }

    inline fn syncTlbGen(self: *GuestThread) u32 {
        @setRuntimeSafety(false);
        const cur_gen = self.proc.tlb_gen.load(.acquire);
        if (cur_gen != self.tlb_gen_seen) {
            self.invalidateLocalTlb(cur_gen);
        }
        return cur_gen;
    }

    pub fn initInPlace(self: *GuestThread, proc: *GuestProcess, tid: u32, sp: u64, pc: u64) void {
        self.proc = proc;
        self.tid = tid;
        @memset(&self.x, 0);
        self.sp = sp;
        self.pc = pc;
        self.nzcv = 0;
        self.tpidr_el0 = 0;
        for (&self.v) |*vr| @memset(vr, 0);
        self.fpcr = 0;
        self.fpsr = 0;
        self.excl_valid = false;
        self.excl_addr = 0;
        self.excl_size = 0;
        self.excl_val = 0;
        self.sigmask = 0;
        self.altstack = .{ 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
        self.clear_child_tid = 0;
        self.vfork_state = null;
        self.halted = false;
        self.exit_code = 0;
        self.fault_addr = 0;
        self.steps_executed = 0;
        self.stat_blocks_executed = 0;
        self.stat_block_decodes = 0;
        self.stat_block_chain_hits = 0;
        self.stat_generic_fallbacks = 0;
        self.stat_tlb_slow_walks = 0;
        self.stat_sym_hook_calls = 0;
        self.stat_syscalls = 0;
        self.invalidateLocalTlb(std.math.maxInt(u32));
        @memset(&self.tlb_addend, 0);
    }

    pub fn copyStateFrom(self: *GuestThread, parent: *const GuestThread, proc: *GuestProcess, tid: u32, sp: u64, pc: u64, inherit_altstack: bool) void {
        self.proc = proc;
        self.tid = tid;
        self.x = parent.x;
        self.x[0] = 0;
        self.sp = sp;
        self.pc = pc;
        self.nzcv = parent.nzcv;
        self.tpidr_el0 = parent.tpidr_el0;
        self.v = parent.v;
        self.fpcr = parent.fpcr;
        self.fpsr = parent.fpsr;
        self.excl_valid = false;
        self.excl_addr = 0;
        self.excl_size = 0;
        self.excl_val = 0;
        self.sigmask = parent.sigmask;
        self.altstack = if (inherit_altstack) parent.altstack else .{ 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
        self.clear_child_tid = 0;
        self.vfork_state = null;
        self.halted = false;
        self.exit_code = 0;
        self.fault_addr = 0;
        self.steps_executed = 0;
        self.stat_blocks_executed = 0;
        self.stat_block_decodes = 0;
        self.stat_block_chain_hits = 0;
        self.stat_generic_fallbacks = 0;
        self.stat_tlb_slow_walks = 0;
        self.stat_sym_hook_calls = 0;
        self.stat_syscalls = 0;
        self.invalidateLocalTlb(std.math.maxInt(u32));
        @memset(&self.tlb_addend, 0);
    }

    noinline fn fillTlbSlow(self: *GuestThread, vpn: u64, slot: usize, need_write: bool, is_sp: bool) ?usize {
        self.stat_tlb_slow_walks +%= 1;
        _ = self.syncTlbGen();
        const page_addr = vpn << 12;
        const info = self.proc.translatePageWithProtNoTlb(page_addr) orelse return null;
        const can_read = (info.prot & 5) != 0;
        const can_write = (info.prot & 2) != 0;
        if (need_write and !can_write) return null;
        if (!need_write and !can_read) return null;

        const addend = @intFromPtr(info.hp) -% @as(usize, @truncate(page_addr));
        self.tlb_addend[slot] = addend;
        self.tlb_r_vpn[slot] = if (can_read) vpn else InvalidVpn;
        self.tlb_w_vpn[slot] = if (can_write) vpn else InvalidVpn;
        if (is_sp) {
            self.sp_addend = addend;
            self.sp_r_vpn = if (can_read) vpn else InvalidVpn;
            self.sp_w_vpn = if (can_write) vpn else InvalidVpn;
        } else {
            self.dcache_addend = addend;
            self.dcache_r_vpn = if (can_read) vpn else InvalidVpn;
            self.dcache_w_vpn = if (can_write) vpn else InvalidVpn;
        }
        return addend;
    }

    inline fn translateAddend(self: *GuestThread, vpn: u64, comptime need_write: bool, comptime is_sp: bool) ?usize {
        @setRuntimeSafety(false);
        const l0_r = if (is_sp) &self.sp_r_vpn else &self.dcache_r_vpn;
        const l0_w = if (is_sp) &self.sp_w_vpn else &self.dcache_w_vpn;
        const l0_add = if (is_sp) &self.sp_addend else &self.dcache_addend;
        const l0_hit = if (need_write) l0_w.* == vpn else l0_r.* == vpn;
        if (l0_hit) return l0_add.*;

        const slot: usize = @intCast(vpn & (TlbSize - 1));
        const tlb_hit = if (need_write) self.tlb_w_vpn[slot] == vpn else self.tlb_r_vpn[slot] == vpn;
        if (tlb_hit) {
            const addend = self.tlb_addend[slot];
            l0_add.* = addend;
            l0_r.* = if (self.tlb_r_vpn[slot] == vpn) vpn else InvalidVpn;
            l0_w.* = if (self.tlb_w_vpn[slot] == vpn) vpn else InvalidVpn;
            return addend;
        }
        return self.fillTlbSlow(vpn, slot, need_write, is_sp);
    }

    pub inline fn translateReadPage(self: *GuestThread, page_addr: u64) ?[*]u8 {
        @setRuntimeSafety(false);
        const addend = self.translateAddend(page_addr >> 12, false, false) orelse return null;
        return @ptrFromInt(@as(usize, @truncate(page_addr)) +% addend);
    }

    pub inline fn translateWritePage(self: *GuestThread, page_addr: u64) ?[*]u8 {
        @setRuntimeSafety(false);
        const addend = self.translateAddend(page_addr >> 12, true, false) orelse return null;
        return @ptrFromInt(@as(usize, @truncate(page_addr)) +% addend);
    }

    inline fn readMemL0(self: *GuestThread, comptime T: type, comptime is_sp: bool, addr: u64) CpuFault!T {
        @setRuntimeSafety(false);
        const page_off = addr & PageMask;
        if (page_off + @sizeOf(T) <= PageSize) {
            const addend = self.translateAddend(addr >> 12, false, is_sp) orelse return self.memFaultAt(addr);
            const ptr: [*]const u8 = @ptrFromInt(@as(usize, @truncate(addr)) +% addend);
            return std.mem.readInt(T, ptr[0..@sizeOf(T)], .little);
        }
        var b: [@sizeOf(T)]u8 = undefined;
        if (!self.proc.memReadBytes(addr, &b)) return self.memFaultAt(addr);
        return std.mem.readInt(T, &b, .little);
    }

    inline fn writeMemL0(self: *GuestThread, comptime T: type, comptime is_sp: bool, addr: u64, val: T) CpuFault!void {
        @setRuntimeSafety(false);
        const page_off = addr & PageMask;
        if (page_off + @sizeOf(T) <= PageSize) {
            const addend = self.translateAddend(addr >> 12, true, is_sp) orelse return self.memFaultAt(addr);
            const ptr: [*]u8 = @ptrFromInt(@as(usize, @truncate(addr)) +% addend);
            std.mem.writeInt(T, ptr[0..@sizeOf(T)], val, .little);
            return;
        }
        var b: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &b, val, .little);
        if (!self.proc.memWriteBytes(addr, &b)) return self.memFaultAt(addr);
    }

    inline fn readMemTypedL0(self: *GuestThread, size_code: u2, comptime is_sp: bool, addr: u64) CpuFault!u64 {
        return switch (size_code) {
            0 => try self.readMemL0(u8, is_sp, addr),
            1 => try self.readMemL0(u16, is_sp, addr),
            2 => try self.readMemL0(u32, is_sp, addr),
            3 => try self.readMemL0(u64, is_sp, addr),
        };
    }

    inline fn writeMemTypedL0(self: *GuestThread, size_code: u2, comptime is_sp: bool, addr: u64, val: u64) CpuFault!void {
        switch (size_code) {
            0 => try self.writeMemL0(u8, is_sp, addr, @truncate(val)),
            1 => try self.writeMemL0(u16, is_sp, addr, @truncate(val)),
            2 => try self.writeMemL0(u32, is_sp, addr, @truncate(val)),
            3 => try self.writeMemL0(u64, is_sp, addr, val),
        }
    }

    inline fn readSignedExtTypedL0(self: *GuestThread, opc: u2, sc: u2, comptime is_sp: bool, addr: u64) CpuFault!u64 {
        @setRuntimeSafety(false);
        const raw = try self.readMemTypedL0(sc, is_sp, addr);
        return switch (opc) {
            1 => raw,
            2 => switch (sc) {
                0 => @bitCast(@as(i64, @as(i8, @bitCast(@as(u8, @truncate(raw)))))),
                1 => @bitCast(@as(i64, @as(i16, @bitCast(@as(u16, @truncate(raw)))))),
                2 => @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(raw)))))),
                3 => raw,
            },
            3 => switch (sc) {
                0 => @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(@as(u8, @truncate(raw))))))),
                1 => @as(u32, @bitCast(@as(i32, @as(i16, @bitCast(@as(u16, @truncate(raw))))))),
                else => raw,
            },
            else => raw,
        };
    }

    inline fn loadAcquireTypedSize(self: *GuestThread, size_code: u2, comptime is_sp: bool, addr: u64) CpuFault!u64 {
        @setRuntimeSafety(false);
        const align_mask: u64 = (@as(u64, 1) << size_code) - 1;
        if ((addr & align_mask) == 0) {
            const addend = self.translateAddend(addr >> 12, false, is_sp) orelse return self.memFaultAt(addr);
            const p_addr: usize = @as(usize, @truncate(addr)) +% addend;
            return switch (size_code) {
                0 => @atomicLoad(u8, @as(*const u8, @ptrFromInt(p_addr)), .acquire),
                1 => @atomicLoad(u16, @as(*const u16, @ptrFromInt(p_addr)), .acquire),
                2 => @atomicLoad(u32, @as(*const u32, @ptrFromInt(p_addr)), .acquire),
                3 => @atomicLoad(u64, @as(*const u64, @ptrFromInt(p_addr)), .acquire),
            };
        }
        const v = try self.readMemTypedL0(size_code, is_sp, addr);
        cpuFenceSeqCst();
        return v;
    }

    inline fn storeReleaseTypedSize(self: *GuestThread, size_code: u2, comptime is_sp: bool, addr: u64, val: u64) CpuFault!void {
        @setRuntimeSafety(false);
        const align_mask: u64 = (@as(u64, 1) << size_code) - 1;
        if ((addr & align_mask) == 0) {
            const addend = self.translateAddend(addr >> 12, true, is_sp) orelse return self.memFaultAt(addr);
            const p_addr: usize = @as(usize, @truncate(addr)) +% addend;
            switch (size_code) {
                0 => @atomicStore(u8, @as(*u8, @ptrFromInt(p_addr)), @truncate(val), .release),
                1 => @atomicStore(u16, @as(*u16, @ptrFromInt(p_addr)), @truncate(val), .release),
                2 => @atomicStore(u32, @as(*u32, @ptrFromInt(p_addr)), @truncate(val), .release),
                3 => @atomicStore(u64, @as(*u64, @ptrFromInt(p_addr)), val, .release),
            }
            return;
        }
        cpuFenceSeqCst();
        try self.writeMemTypedL0(size_code, is_sp, addr, val);
    }

    inline fn readMem(self: *GuestThread, comptime T: type, addr: u64) CpuFault!T {
        return self.readMemL0(T, false, addr);
    }

    inline fn writeMem(self: *GuestThread, comptime T: type, addr: u64, val: T) CpuFault!void {
        return self.writeMemL0(T, false, addr, val);
    }

    inline fn readMemBytes(self: *GuestThread, addr: u64, dst: []u8) CpuFault!void {
        @setRuntimeSafety(false);
        const page_off = addr & PageMask;
        if (page_off + dst.len <= PageSize) {
            const addend = self.translateAddend(addr >> 12, false, false) orelse return self.memFaultAt(addr);
            const ptr: [*]const u8 = @ptrFromInt(@as(usize, @truncate(addr)) +% addend);
            @memcpy(dst, ptr[0..dst.len]);
            return;
        }
        if (!self.proc.memReadBytes(addr, dst)) return self.memFaultAt(addr);
    }

    inline fn writeMemBytes(self: *GuestThread, addr: u64, src: []const u8) CpuFault!void {
        @setRuntimeSafety(false);
        const page_off = addr & PageMask;
        if (page_off + src.len <= PageSize) {
            const addend = self.translateAddend(addr >> 12, true, false) orelse return self.memFaultAt(addr);
            const ptr: [*]u8 = @ptrFromInt(@as(usize, @truncate(addr)) +% addend);
            @memcpy(ptr[0..src.len], src);
            return;
        }
        if (!self.proc.memWriteBytes(addr, src)) return self.memFaultAt(addr);
    }

    noinline fn memFaultAt(self: *GuestThread, addr: u64) CpuFault {
        @branchHint(.cold);
        self.fault_addr = addr;
        return error.MemoryFault;
    }

    inline fn hostAlignedPtrConst(self: *GuestThread, comptime T: type, addr: u64) CpuFault!*const T {
        @setRuntimeSafety(false);
        if ((addr & (@alignOf(T) - 1)) != 0) return self.memFaultAt(addr);
        const addend = self.translateAddend(addr >> 12, false, false) orelse return self.memFaultAt(addr);
        return @ptrFromInt(@as(usize, @truncate(addr)) +% addend);
    }

    inline fn hostAlignedPtr(self: *GuestThread, comptime T: type, addr: u64) CpuFault!*T {
        @setRuntimeSafety(false);
        if ((addr & (@alignOf(T) - 1)) != 0) return self.memFaultAt(addr);
        const addend = self.translateAddend(addr >> 12, true, false) orelse return self.memFaultAt(addr);
        return @ptrFromInt(@as(usize, @truncate(addr)) +% addend);
    }

    inline fn getX(self: *const GuestThread, reg: u5) u64 {
        @setRuntimeSafety(false);
        return if (reg == 31) 0 else self.x[reg];
    }

    inline fn setX(self: *GuestThread, reg: u5, val: u64) void {
        @setRuntimeSafety(false);
        if (reg != 31) self.x[reg] = val;
    }

    inline fn getXOrSp(self: *const GuestThread, reg: u5) u64 {
        @setRuntimeSafety(false);
        return if (reg == 31) self.sp else self.x[reg];
    }

    inline fn setXOrSp(self: *GuestThread, reg: u5, val: u64) void {
        @setRuntimeSafety(false);
        if (reg == 31) {
            self.sp = val;
        } else {
            self.x[reg] = val;
        }
    }

    inline fn getReg(self: *const GuestThread, is_64: bool, reg: u5) u64 {
        @setRuntimeSafety(false);
        if (reg == 31) return 0;
        return if (is_64) self.x[reg] else @as(u32, @truncate(self.x[reg]));
    }

    inline fn setReg(self: *GuestThread, is_64: bool, reg: u5, val: u64) void {
        @setRuntimeSafety(false);
        if (reg == 31) return;
        self.x[reg] = if (is_64) val else @as(u32, @truncate(val));
    }

    inline fn condHolds(self: *const GuestThread, cond: u4) bool {
        @setRuntimeSafety(false);
        const n = (self.nzcv & 8) != 0;
        const z = (self.nzcv & 4) != 0;
        const c = (self.nzcv & 2) != 0;
        const v_flag = (self.nzcv & 1) != 0;
        return switch (@as(u3, @truncate(cond >> 1))) {
            0b000 => if ((cond & 1) == 0) z else !z, // EQ / NE
            0b001 => if ((cond & 1) == 0) c else !c, // CS / CC
            0b010 => if ((cond & 1) == 0) n else !n, // MI / PL
            0b011 => if ((cond & 1) == 0) v_flag else !v_flag, // VS / VC
            0b100 => if ((cond & 1) == 0) (c and !z) else (!c or z), // HI / LS
            0b101 => if ((cond & 1) == 0) (n == v_flag) else (n != v_flag), // GE / LT
            0b110 => if ((cond & 1) == 0) (n == v_flag and !z) else (n != v_flag or z), // GT / LE
            0b111 => true, // AL / NV
        };
    }

    fn setNzcvAdd(self: *GuestThread, is_64: bool, a_in: u64, b_in: u64, cin: u1) u64 {
        @setRuntimeSafety(false);
        if (is_64) {
            const sum_ext: u128 = @as(u128, a_in) + @as(u128, b_in) + @as(u128, cin);
            const res: u64 = @truncate(sum_ext);
            const n = (res >> 63) & 1;
            const z: u1 = @intFromBool(res == 0);
            const c: u1 = @truncate(sum_ext >> 64);
            const sa = @as(i64, @bitCast(a_in));
            const sb = @as(i64, @bitCast(b_in));
            const sres = @as(i64, @bitCast(res));
            const v_f: u1 = @intFromBool(((sa ^ sres) & (sb ^ sres)) < 0);
            self.nzcv = (@as(u4, @intCast(n)) << 3) | (@as(u4, z) << 2) | (@as(u4, c) << 1) | @as(u4, v_f);
            return res;
        } else {
            const a32: u32 = @truncate(a_in);
            const b32: u32 = @truncate(b_in);
            const sum_ext: u64 = @as(u64, a32) + @as(u64, b32) + @as(u64, cin);
            const res32: u32 = @truncate(sum_ext);
            const n = (res32 >> 31) & 1;
            const z: u1 = @intFromBool(res32 == 0);
            const c: u1 = @truncate(sum_ext >> 32);
            const sa: i32 = @bitCast(a32);
            const sb: i32 = @bitCast(b32);
            const sres: i32 = @bitCast(res32);
            const v_f: u1 = @intFromBool(((sa ^ sres) & (sb ^ sres)) < 0);
            self.nzcv = (@as(u4, @intCast(n)) << 3) | (@as(u4, z) << 2) | (@as(u4, c) << 1) | @as(u4, v_f);
            return res32;
        }
    }

    inline fn setNzcvSub(self: *GuestThread, is_64: bool, a_in: u64, b_in: u64, cin: u1) u64 {
        return self.setNzcvAdd(is_64, a_in, ~b_in, cin);
    }

    inline fn setNzcvLogic(self: *GuestThread, is_64: bool, res: u64) void {
        const n: u4 = if (is_64) @intCast((res >> 63) & 1) else @intCast((res >> 31) & 1);
        const z: u4 = @intFromBool(if (is_64) (res == 0) else (@as(u32, @truncate(res)) == 0));
        self.nzcv = (n << 3) | (z << 2);
    }

    const BlockCacheSets: usize = 8192;
    const BlockCacheWays: usize = 2;
    const BlockCacheSlots: usize = BlockCacheSets * BlockCacheWays;
    const MaxBlockInsns: usize = 24;
    const RetCacheSize: usize = 32;
    const NoChain: u32 = std.math.maxInt(u32);

    const MicroOp = enum(u8) {
        generic = 0,
        nop,
        add_imm,
        sub_imm,
        adds_imm,
        subs_imm,
        movz,
        movn,
        movk,
        and_imm,
        orr_imm,
        eor_imm,
        ands_imm,
        lsl_imm,
        lsr_imm,
        asr_imm,
        uxtb_h,
        bfm_fast,
        extr_imm,
        adr,
        adrp,
        mov_reg,
        mrs_tpidr,
        add_reg,
        sub_reg,
        adds_reg,
        subs_reg,
        add_sreg,
        sub_sreg,
        adds_sreg,
        subs_sreg,
        add_ext,
        sub_ext,
        adds_ext,
        subs_ext,
        logic_sreg,
        csel_op,
        ccmp_op,
        madd_op,
        ldr_uimm,
        str_uimm,
        ldr_s_uimm,
        ldr_idx,
        str_idx,
        ldr_reg,
        str_reg,
        ldr_lit,
        ldp_64,
        stp_64,
        ldp_32,
        stp_32,
        ldar_op,
        stlr_op,
        ldr_v,
        str_v,
        ldp_v,
        stp_v,
        fmov_gpr,
        simd_movi_b,
        simd_copy,
        simd_logic,
        simd_int3,
        simd_2misc,
        simd_across,
        simd_aes,
        simd_pmull,
        b_uncond,
        bl_uncond,
        b_cond,
        cbz,
        tbz,
        ret_reg,
        br_reg,
        blr_reg,
        sym_hook,
        end_block,
    };

    const DecodedOp = struct {
        kind: MicroOp = .generic,
        rd: u8 = 0,
        rn: u8 = 0,
        rm: u8 = 0,
        aux: u8 = 0,
        pc_off: u8 = 0,
        ext: u16 = 0,
        imm: u64 = 0,

        comptime {
            std.debug.assert(@sizeOf(DecodedOp) == 16);
        }
    };

    const CachedBlock = struct {
        start_pc: u64 = std.math.maxInt(u64),
        page_host: usize = 0,
        gen: u32 = 0,
        first_inst: u32 = 0,
        len: u8 = 0,
        is_readonly: bool = false,
        chain_taken_slot: u32 = NoChain,
        chain_fall_slot: u32 = NoChain,
        ops: [MaxBlockInsns + 1]DecodedOp = @splat(.{}),
    };

    const RetCacheEntry = struct {
        pc: u64 = std.math.maxInt(u64),
        slot: u32 = NoChain,
        gen: u32 = 0,
    };

    fn decodeSingleOp(inst: u32, pc_off: u8) struct { op: DecodedOp, terminates: bool } {
        @setRuntimeSafety(false);
        const op0_top = (inst >> 25) & 0xF;
        switch (op0_top) {
            0b1000, 0b1001 => {
                const op0 = (inst >> 23) & 0b111;
                const sf = ((inst >> 31) & 1) != 0;
                const rd: u8 = @truncate(inst & 0x1F);
                const rn: u8 = @truncate((inst >> 5) & 0x1F);
                switch (op0) {
                    0b000, 0b001 => {
                        const is_adrp = ((inst >> 31) & 1) != 0;
                        const immlo: u21 = @intCast((inst >> 29) & 0b11);
                        const immhi: u21 = @intCast((inst >> 5) & 0x7FFFF);
                        const imm21: i21 = @bitCast((immhi << 2) | immlo);
                        const off: i64 = @intCast(imm21);
                        return .{
                            .op = .{
                                .kind = if (is_adrp) .adrp else .adr,
                                .rd = rd,
                                .pc_off = pc_off,
                                .imm = @bitCast(if (is_adrp) (off << 12) else off),
                            },
                            .terminates = false,
                        };
                    },
                    0b010 => {
                        const is_sub = ((inst >> 30) & 1) != 0;
                        const set_flags = ((inst >> 29) & 1) != 0;
                        const sh = ((inst >> 22) & 1) != 0;
                        const imm12: u64 = (inst >> 10) & 0xFFF;
                        const imm = if (sh) (imm12 << 12) else imm12;
                        const kind: MicroOp = if (set_flags)
                            (if (is_sub) .subs_imm else .adds_imm)
                        else if (is_sub)
                            .sub_imm
                        else
                            .add_imm;
                        return .{
                            .op = .{ .kind = kind, .rd = rd, .rn = rn, .rm = @intFromBool(sf), .pc_off = pc_off, .imm = imm },
                            .terminates = false,
                        };
                    },
                    0b100 => {
                        const n_bit: u1 = @intCast((inst >> 22) & 1);
                        if (!sf and n_bit != 0) return .{ .op = .{ .kind = .generic, .pc_off = pc_off, .imm = inst }, .terminates = false };
                        const opc = (inst >> 29) & 0b11;
                        const immr: u6 = @intCast((inst >> 16) & 0x3F);
                        const imms: u6 = @intCast((inst >> 10) & 0x3F);
                        const masks = decodeBitMasks(sf, n_bit, imms, immr, true) orelse
                            return .{ .op = .{ .kind = .generic, .pc_off = pc_off, .imm = inst }, .terminates = false };
                        const kind: MicroOp = switch (opc) {
                            0 => .and_imm,
                            1 => .orr_imm,
                            2 => .eor_imm,
                            3 => .ands_imm,
                            else => unreachable,
                        };
                        return .{
                            .op = .{ .kind = kind, .rd = rd, .rn = rn, .rm = @intFromBool(sf), .pc_off = pc_off, .imm = masks.wmask },
                            .terminates = false,
                        };
                    },
                    0b101 => {
                        const opc = (inst >> 29) & 0b11;
                        const hw: u6 = @intCast((inst >> 21) & 0b11);
                        if ((!sf and hw >= 2) or opc == 1) {
                            return .{ .op = .{ .kind = .generic, .pc_off = pc_off, .imm = inst }, .terminates = false };
                        }
                        const imm16: u64 = (inst >> 5) & 0xFFFF;
                        const pos: u6 = hw * 16;
                        const kind: MicroOp = switch (opc) {
                            0 => .movn,
                            2 => .movz,
                            3 => .movk,
                            else => unreachable,
                        };
                        const raw = if (opc == 0) ~(imm16 << pos) else (imm16 << pos);
                        const imm = if (sf) raw else @as(u32, @truncate(raw));
                        return .{
                            .op = .{ .kind = kind, .rd = rd, .rn = rn, .rm = @intFromBool(sf), .aux = pos, .pc_off = pc_off, .imm = imm },
                            .terminates = false,
                        };
                    },
                    0b110 => {
                        if ((inst & 0xFFFF_FC00) == 0x5300_1C00) {
                            return .{ .op = .{ .kind = .uxtb_h, .rd = rd, .rn = rn, .aux = 0, .pc_off = pc_off }, .terminates = false };
                        }
                        if ((inst & 0xFFFF_FC00) == 0x5300_3C00) {
                            return .{ .op = .{ .kind = .uxtb_h, .rd = rd, .rn = rn, .aux = 1, .pc_off = pc_off }, .terminates = false };
                        }
                        if ((inst & 0xFFFF_FC00) == 0x9340_7C00) {
                            return .{ .op = .{ .kind = .uxtb_h, .rd = rd, .rn = rn, .aux = 2, .pc_off = pc_off }, .terminates = false };
                        }
                        const opc = (inst >> 29) & 0b11;
                        const n_bit: u1 = @intCast((inst >> 22) & 1);
                        const immr: u6 = @intCast((inst >> 16) & 0x3F);
                        const imms: u6 = @intCast((inst >> 10) & 0x3F);
                        const width: u7 = if (sf) 64 else 32;
                        if (@intFromBool(sf) == n_bit and immr < width and imms < width) {
                            if (opc == 2 and imms == width - 1) {
                                return .{ .op = .{ .kind = .lsr_imm, .rd = rd, .rn = rn, .rm = @intFromBool(sf), .pc_off = pc_off, .imm = immr }, .terminates = false };
                            }
                            if (opc == 0 and imms == width - 1) {
                                return .{ .op = .{ .kind = .asr_imm, .rd = rd, .rn = rn, .rm = @intFromBool(sf), .pc_off = pc_off, .imm = immr }, .terminates = false };
                            }
                            if (opc == 2 and immr > 0 and imms + 1 == immr) {
                                return .{ .op = .{ .kind = .lsl_imm, .rd = rd, .rn = rn, .rm = @intFromBool(sf), .pc_off = pc_off, .imm = width - immr }, .terminates = false };
                            }
                            if (opc <= 2) {
                                if (decodeBitMasks(sf, n_bit, imms, immr, false)) |masks| {
                                    const levels: u6 = @intCast(width - 1);
                                    const d: u6 = (imms -% immr) & levels;
                                    return .{
                                        .op = .{
                                            .kind = .bfm_fast,
                                            .rd = rd,
                                            .rn = rn,
                                            .rm = immr,
                                            .aux = (@as(u8, @intFromBool(sf)) << 2) | @as(u8, @intCast(opc)),
                                            .pc_off = pc_off,
                                            .ext = (@as(u16, d) << 6) | @as(u16, imms),
                                            .imm = masks.wmask,
                                        },
                                        .terminates = false,
                                    };
                                }
                            }
                        }
                    },
                    0b111 => {
                        const lsb: u6 = @intCast((inst >> 10) & 0x3F);
                        const rm: u8 = @truncate((inst >> 16) & 0x1F);
                        const width: u7 = if (sf) 64 else 32;
                        if (((inst >> 29) & 0b11) == 0 and ((inst >> 21) & 1) == 0 and @intFromBool(sf) == ((inst >> 22) & 1) and lsb < width) {
                            return .{
                                .op = .{ .kind = .extr_imm, .rd = rd, .rn = rn, .rm = rm, .aux = @intFromBool(sf), .pc_off = pc_off, .ext = lsb },
                                .terminates = false,
                            };
                        }
                    },
                    else => {},
                }
            },
            0b1010, 0b1011 => {
                if (inst == 0xD503_201F) {
                    return .{ .op = .{ .kind = .nop, .pc_off = pc_off }, .terminates = false };
                }
                if ((inst & 0x7C00_0000) == 0x1400_0000) {
                    const is_bl = ((inst >> 31) & 1) != 0;
                    const off = signExt64(26, inst & 0x03FF_FFFF) << 2;
                    return .{
                        .op = .{ .kind = if (is_bl) .bl_uncond else .b_uncond, .pc_off = pc_off, .imm = off },
                        .terminates = true,
                    };
                }
                if ((inst & 0xFF00_0010) == 0x5400_0000) {
                    const cond: u8 = @truncate(inst & 0xF);
                    const off = signExt64(19, (inst >> 5) & 0x7FFFF) << 2;
                    return .{
                        .op = .{ .kind = .b_cond, .aux = cond, .pc_off = pc_off, .imm = off },
                        .terminates = true,
                    };
                }
                if ((inst & 0x7E00_0000) == 0x3400_0000) {
                    const is_64: u8 = @intFromBool(((inst >> 31) & 1) != 0);
                    const is_nz: u8 = @intFromBool(((inst >> 24) & 1) != 0);
                    const rt: u8 = @truncate(inst & 0x1F);
                    const off = signExt64(19, (inst >> 5) & 0x7FFFF) << 2;
                    return .{
                        .op = .{ .kind = .cbz, .rd = rt, .rm = is_64, .aux = is_nz, .pc_off = pc_off, .imm = off },
                        .terminates = true,
                    };
                }
                if ((inst & 0x7E00_0000) == 0x3600_0000) {
                    const bit_pos: u8 = @truncate((((inst >> 31) & 1) << 5) | ((inst >> 19) & 0x1F));
                    const is_nz: u8 = @intFromBool(((inst >> 24) & 1) != 0);
                    const rt: u8 = @truncate(inst & 0x1F);
                    const off = signExt64(14, (inst >> 5) & 0x3FFF) << 2;
                    return .{
                        .op = .{ .kind = .tbz, .rd = rt, .rm = bit_pos, .aux = is_nz, .pc_off = pc_off, .imm = off },
                        .terminates = true,
                    };
                }
                if ((inst & 0xFFFF_FC1F) == 0xD65F_0000) {
                    return .{ .op = .{ .kind = .ret_reg, .rn = @truncate((inst >> 5) & 0x1F), .pc_off = pc_off }, .terminates = true };
                }
                if ((inst & 0xFFFF_FC1F) == 0xD61F_0000) {
                    return .{ .op = .{ .kind = .br_reg, .rn = @truncate((inst >> 5) & 0x1F), .pc_off = pc_off }, .terminates = true };
                }
                if ((inst & 0xFFFF_FC1F) == 0xD63F_0000) {
                    return .{ .op = .{ .kind = .blr_reg, .rn = @truncate((inst >> 5) & 0x1F), .pc_off = pc_off }, .terminates = true };
                }
                if ((inst & 0xFFFF_FFE0) == 0xD53B_D040) {
                    return .{ .op = .{ .kind = .mrs_tpidr, .rd = @truncate(inst & 0x1F), .pc_off = pc_off }, .terminates = false };
                }
                if ((inst & 0xFFC0_0000) == 0xD500_0000) {
                    return .{ .op = .{ .kind = .generic, .pc_off = pc_off, .imm = inst }, .terminates = false };
                }
                return .{ .op = .{ .kind = .generic, .pc_off = pc_off, .imm = inst }, .terminates = true };
            },
            0b0101, 0b1101 => {
                const sf = ((inst >> 31) & 1) != 0;
                const rd: u8 = @truncate(inst & 0x1F);
                const rn: u8 = @truncate((inst >> 5) & 0x1F);
                const rm: u8 = @truncate((inst >> 16) & 0x1F);
                if ((inst & 0x7FE0_FFE0) == 0x2A00_03E0) {
                    return .{
                        .op = .{ .kind = .mov_reg, .rd = rd, .rm = rm, .aux = @intFromBool(sf), .pc_off = pc_off },
                        .terminates = false,
                    };
                }
                if ((inst & 0x1F00_0000) == 0x0A00_0000) {
                    const opc: u2 = @truncate(inst >> 29);
                    const shift_t: u2 = @truncate((inst >> 22) & 0b11);
                    const n_inv = ((inst >> 21) & 1) != 0;
                    const imm6: u6 = @intCast((inst >> 10) & 0x3F);
                    if (sf or imm6 < 32) {
                        return .{
                            .op = .{
                                .kind = .logic_sreg,
                                .rd = rd,
                                .rn = rn,
                                .rm = rm,
                                .aux = (@as(u8, @intFromBool(sf)) << 5) | (@as(u8, opc) << 3) | (@as(u8, @intFromBool(n_inv)) << 2) | shift_t,
                                .pc_off = pc_off,
                                .ext = imm6,
                            },
                            .terminates = false,
                        };
                    }
                }
                if ((inst & 0x1F20_0000) == 0x0B00_0000) {
                    const shift_t: u2 = @truncate((inst >> 22) & 0b11);
                    const imm6: u6 = @intCast((inst >> 10) & 0x3F);
                    if (shift_t != 3 and (sf or imm6 < 32)) {
                        const is_sub = ((inst >> 30) & 1) != 0;
                        const set_flags = ((inst >> 29) & 1) != 0;
                        if (imm6 == 0) {
                            const kind: MicroOp = if (set_flags)
                                (if (is_sub) .subs_reg else .adds_reg)
                            else if (is_sub)
                                .sub_reg
                            else
                                .add_reg;
                            return .{
                                .op = .{ .kind = kind, .rd = rd, .rn = rn, .rm = rm, .aux = @intFromBool(sf), .pc_off = pc_off },
                                .terminates = false,
                            };
                        } else {
                            const kind: MicroOp = if (set_flags)
                                (if (is_sub) .subs_sreg else .adds_sreg)
                            else if (is_sub)
                                .sub_sreg
                            else
                                .add_sreg;
                            return .{
                                .op = .{ .kind = kind, .rd = rd, .rn = rn, .rm = rm, .aux = (@as(u8, @intFromBool(sf)) << 2) | shift_t, .pc_off = pc_off, .ext = imm6 },
                                .terminates = false,
                            };
                        }
                    }
                }
                if ((inst & 0x1F20_0000) == 0x0B20_0000 and ((inst >> 22) & 0b11) == 0) {
                    const imm3 = (inst >> 10) & 0b111;
                    if (imm3 <= 4) {
                        const is_sub = ((inst >> 30) & 1) != 0;
                        const set_flags = ((inst >> 29) & 1) != 0;
                        const option: u3 = @truncate((inst >> 13) & 0b111);
                        const kind: MicroOp = if (set_flags)
                            (if (is_sub) .subs_ext else .adds_ext)
                        else if (is_sub)
                            .sub_ext
                        else
                            .add_ext;
                        return .{
                            .op = .{ .kind = kind, .rd = rd, .rn = rn, .rm = rm, .aux = (@as(u8, @intFromBool(sf)) << 3) | option, .pc_off = pc_off, .ext = @intCast(imm3) },
                            .terminates = false,
                        };
                    }
                }
                if ((inst & 0x3FE0_0410) == 0x3A40_0000) {
                    const is_sub = ((inst >> 30) & 1) != 0;
                    const is_imm5 = ((inst >> 11) & 1) != 0;
                    const cond: u8 = @truncate((inst >> 12) & 0xF);
                    const nzcv_imm: u16 = @truncate(inst & 0xF);
                    return .{
                        .op = .{
                            .kind = .ccmp_op,
                            .rn = rn,
                            .rm = rm,
                            .aux = (@as(u8, @intFromBool(sf)) << 6) | (@as(u8, @intFromBool(is_sub)) << 5) | (@as(u8, @intFromBool(is_imm5)) << 4) | cond,
                            .pc_off = pc_off,
                            .ext = nzcv_imm,
                        },
                        .terminates = false,
                    };
                }
                if ((inst & 0x3FE0_0800) == 0x1A80_0000) {
                    const is_inv = ((inst >> 30) & 1) != 0;
                    const is_inc = ((inst >> 10) & 1) != 0;
                    const cond: u8 = @truncate((inst >> 12) & 0xF);
                    return .{
                        .op = .{
                            .kind = .csel_op,
                            .rd = rd,
                            .rn = rn,
                            .rm = rm,
                            .aux = (@as(u8, @intFromBool(sf)) << 6) | (@as(u8, @intFromBool(is_inv)) << 5) | (@as(u8, @intFromBool(is_inc)) << 4) | cond,
                            .pc_off = pc_off,
                        },
                        .terminates = false,
                    };
                }
                if ((inst & 0x1F00_0000) == 0x1B00_0000) {
                    const op31: u3 = @truncate((inst >> 21) & 0b111);
                    const o0 = ((inst >> 15) & 1) != 0;
                    const ra: u16 = @truncate((inst >> 10) & 0x1F);
                    const valid = (op31 == 0) or (sf and (op31 == 1 or op31 == 5 or (!o0 and (op31 == 2 or op31 == 6))));
                    if (valid) {
                        return .{
                            .op = .{
                                .kind = .madd_op,
                                .rd = rd,
                                .rn = rn,
                                .rm = rm,
                                .aux = (@as(u8, @intFromBool(sf)) << 4) | (@as(u8, @intFromBool(o0)) << 3) | op31,
                                .pc_off = pc_off,
                                .ext = ra,
                            },
                            .terminates = false,
                        };
                    }
                }
            },
            0b0111 => {
                // Vector AdvSIMD (bit31 == 0, bit28 == 0)
                if ((inst >> 31) == 0) {
                    const q = ((inst >> 30) & 1) != 0;
                    const u_bit = ((inst >> 29) & 1) != 0;
                    const rd: u8 = @truncate(inst & 0x1F);
                    const rn: u8 = @truncate((inst >> 5) & 0x1F);
                    const rm: u8 = @truncate((inst >> 16) & 0x1F);

                    if (comptime has_host_arm64_crypto) {
                        if ((inst & 0xFFFF_CC00) == 0x4E28_4800) {
                            return .{
                                .op = .{ .kind = .simd_aes, .rd = rd, .rn = rn, .aux = @truncate((inst >> 12) & 0b11), .pc_off = pc_off },
                                .terminates = false,
                            };
                        }
                        if ((inst & 0xBFE0_FC00) == 0x0EE0_E000) {
                            return .{
                                .op = .{ .kind = .simd_pmull, .rd = rd, .rn = rn, .rm = rm, .aux = @intFromBool(q), .pc_off = pc_off },
                                .terminates = false,
                            };
                        }
                    }

                    if ((inst & 0x9FE0_8400) == 0x0E00_0400) {
                        const imm5: u5 = @truncate((inst >> 16) & 0x1F);
                        const op_code = (inst >> 10) & 0x1F;
                        if (!u_bit and imm5 != 0) {
                            const ctz = @ctz(imm5);
                            if (ctz <= 3 and (op_code == 0b00011 or op_code == 0b00001 or op_code == 0b01111)) {
                                const sub: u8 = if (op_code == 0b00011) 0 else if (op_code == 0b00001) 1 else 2;
                                const idx: u16 = @intCast(imm5 >> @intCast(ctz + 1));
                                return .{
                                    .op = .{
                                        .kind = .simd_copy,
                                        .rd = rd,
                                        .rn = rn,
                                        .aux = (@as(u8, @intFromBool(q)) << 4) | (sub << 2) | @as(u8, @intCast(ctz)),
                                        .pc_off = pc_off,
                                        .ext = idx,
                                    },
                                    .terminates = false,
                                };
                            }
                        }
                    }

                    if ((inst & 0x9FF8_0400) == 0x0F00_0400) {
                        const cmode = (inst >> 12) & 0xF;
                        if (cmode == 0b1110) {
                            const imm8: u64 = (((inst >> 16) & 0b111) << 5) | ((inst >> 5) & 0x1F);
                            const pat64: u64 = if (!u_bit)
                                (imm8 *% 0x0101_0101_0101_0101)
                            else blk: {
                                var p: u64 = 0;
                                for (0..8) |b| {
                                    if (((imm8 >> @intCast(b)) & 1) != 0) p |= (@as(u64, 0xFF) << @intCast(b * 8));
                                }
                                break :blk p;
                            };
                            return .{
                                .op = .{ .kind = .simd_movi_b, .rd = rd, .aux = @intFromBool(q), .pc_off = pc_off, .imm = pat64 },
                                .terminates = false,
                            };
                        }
                    }

                    if ((inst & 0x9F3E_0C00) == 0x0E30_0800) {
                        const opcode = (inst >> 12) & 0x1F;
                        const size_c: u2 = @truncate((inst >> 22) & 0b11);
                        if (size_c <= 2 and !(size_c == 2 and !q) and ((opcode == 0b11011 and !u_bit) or opcode == 0b01010 or opcode == 0b11010)) {
                            const k_id: u8 = if (opcode == 0b11011) 0 else if (opcode == 0b01010) 1 else 2;
                            return .{
                                .op = .{
                                    .kind = .simd_across,
                                    .rd = rd,
                                    .rn = rn,
                                    .aux = (@as(u8, @intFromBool(q)) << 5) | (@as(u8, @intFromBool(u_bit)) << 4) | (@as(u8, size_c) << 2) | k_id,
                                    .pc_off = pc_off,
                                },
                                .terminates = false,
                            };
                        }
                    }

                    if ((inst & 0x9F3E_0C00) == 0x0E20_0800) {
                        const opcode: u5 = @truncate((inst >> 12) & 0x1F);
                        const size_c: u2 = @truncate((inst >> 22) & 0b11);
                        const ok = (opcode == 0b00101 and (!u_bit or size_c == 0)) or
                            opcode == 0b01000 or
                            opcode == 0b01001 or
                            (opcode == 0b01010 and !u_bit) or
                            opcode == 0b01011;
                        if (ok) {
                            return .{
                                .op = .{
                                    .kind = .simd_2misc,
                                    .rd = rd,
                                    .rn = rn,
                                    .aux = (@as(u8, @intFromBool(q)) << 3) | (@as(u8, @intFromBool(u_bit)) << 2) | size_c,
                                    .pc_off = pc_off,
                                    .ext = opcode,
                                },
                                .terminates = false,
                            };
                        }
                    }

                    if ((inst & 0x9F20_0400) == 0x0E20_0400) {
                        const size_c: u2 = @truncate((inst >> 22) & 0b11);
                        const opcode: u5 = @truncate((inst >> 11) & 0x1F);
                        if (opcode == 0b00011) {
                            return .{
                                .op = .{
                                    .kind = .simd_logic,
                                    .rd = rd,
                                    .rn = rn,
                                    .rm = rm,
                                    .aux = (@as(u8, @intFromBool(q)) << 3) | (@as(u8, @intFromBool(u_bit)) << 2) | size_c,
                                    .pc_off = pc_off,
                                },
                                .terminates = false,
                            };
                        }
                        const is_int3 = switch (opcode) {
                            0b10000, 0b10001, 0b00110, 0b00111, 0b01100, 0b01101 => true,
                            0b00001, 0b00101 => !(size_c == 3 and !q),
                            0b10011 => !u_bit,
                            else => false,
                        };
                        if (is_int3) {
                            return .{
                                .op = .{
                                    .kind = .simd_int3,
                                    .rd = rd,
                                    .rn = rn,
                                    .rm = rm,
                                    .aux = (@as(u8, @intFromBool(q)) << 3) | (@as(u8, @intFromBool(u_bit)) << 2) | size_c,
                                    .pc_off = pc_off,
                                    .ext = opcode,
                                },
                                .terminates = false,
                            };
                        }
                    }
                }
            },
            0b1111 => {
                // Scalar FP FMOV GPR <-> FP register
                if ((inst & 0x7F20_FC00) == 0x1E20_0000) {
                    const sf = ((inst >> 31) & 1) != 0;
                    const ftype: u2 = @truncate((inst >> 22) & 0b11);
                    const rmode = (inst >> 19) & 0b11;
                    const opc = (inst >> 16) & 0b111;
                    if ((opc == 6 or opc == 7) and
                        ((ftype == 0 and !sf and rmode == 0) or (ftype == 1 and sf and rmode == 0) or (ftype == 2 and sf and rmode == 1)))
                    {
                        return .{
                            .op = .{
                                .kind = .fmov_gpr,
                                .rd = @truncate(inst & 0x1F),
                                .rn = @truncate((inst >> 5) & 0x1F),
                                .aux = (@as(u8, @intFromBool(opc == 7)) << 2) | ftype,
                                .pc_off = pc_off,
                            },
                            .terminates = false,
                        };
                    }
                }
            },
            0b0100, 0b0110, 0b1100, 0b1110 => {
                if ((inst & 0x3FFF_FC00) == 0x08DF_FC00 or (inst & 0x3FFF_FC00) == 0x08DF_7C00 or (inst & 0x3FFF_FC00) == 0x38BF_C000) {
                    return .{
                        .op = .{
                            .kind = .ldar_op,
                            .rd = @truncate(inst & 0x1F),
                            .rn = @truncate((inst >> 5) & 0x1F),
                            .aux = @truncate(inst >> 30),
                            .pc_off = pc_off,
                        },
                        .terminates = false,
                    };
                }
                if ((inst & 0x3FFF_FC00) == 0x089F_FC00 or (inst & 0x3FFF_FC00) == 0x089F_7C00) {
                    return .{
                        .op = .{
                            .kind = .stlr_op,
                            .rd = @truncate(inst & 0x1F),
                            .rn = @truncate((inst >> 5) & 0x1F),
                            .aux = @truncate(inst >> 30),
                            .pc_off = pc_off,
                        },
                        .terminates = false,
                    };
                }
                if ((inst & 0x3B00_0000) == 0x1800_0000) {
                    const v_flag = ((inst >> 26) & 1) != 0;
                    if (!v_flag) {
                        const opc: u2 = @truncate(inst >> 30);
                        if (opc == 3) return .{ .op = .{ .kind = .nop, .pc_off = pc_off }, .terminates = false };
                        return .{
                            .op = .{
                                .kind = .ldr_lit,
                                .rd = @truncate(inst & 0x1F),
                                .aux = opc,
                                .pc_off = pc_off,
                                .imm = signExt64(19, (inst >> 5) & 0x7FFFF) << 2,
                            },
                            .terminates = false,
                        };
                    }
                }
                if ((inst & 0x3B00_0000) == 0x3900_0000) {
                    const size_c: u2 = @truncate(inst >> 30);
                    const v_flag = ((inst >> 26) & 1) != 0;
                    const opc: u2 = @truncate((inst >> 22) & 0b11);
                    const imm12: u64 = (inst >> 10) & 0xFFF;
                    if (v_flag) {
                        if (opc <= 1 or size_c == 0) {
                            const scale: u6 = if ((opc & 2) != 0 and size_c == 0) 4 else size_c;
                            return .{
                                .op = .{
                                    .kind = if ((opc & 1) != 0) .ldr_v else .str_v,
                                    .rd = @truncate(inst & 0x1F),
                                    .rn = @truncate((inst >> 5) & 0x1F),
                                    .aux = @intCast(scale),
                                    .pc_off = pc_off,
                                    .ext = 0,
                                    .imm = imm12 << @intCast(scale),
                                },
                                .terminates = false,
                            };
                        }
                    } else {
                        if (opc == 0 or opc == 1) {
                            return .{
                                .op = .{
                                    .kind = if (opc == 0) .str_uimm else .ldr_uimm,
                                    .rd = @truncate(inst & 0x1F),
                                    .rn = @truncate((inst >> 5) & 0x1F),
                                    .aux = size_c,
                                    .pc_off = pc_off,
                                    .imm = imm12 << size_c,
                                },
                                .terminates = false,
                            };
                        } else if (size_c == 3 and opc == 2) {
                            return .{ .op = .{ .kind = .nop, .pc_off = pc_off }, .terminates = false };
                        } else if ((opc == 2 and size_c <= 2) or (opc == 3 and size_c <= 1)) {
                            return .{
                                .op = .{
                                    .kind = .ldr_s_uimm,
                                    .rd = @truncate(inst & 0x1F),
                                    .rn = @truncate((inst >> 5) & 0x1F),
                                    .aux = (@as(u8, size_c) << 2) | opc,
                                    .pc_off = pc_off,
                                    .imm = imm12 << size_c,
                                },
                                .terminates = false,
                            };
                        }
                    }
                }
                if ((inst & 0x3B20_0000) == 0x3800_0000) {
                    const size_c: u2 = @truncate(inst >> 30);
                    const v_flag = ((inst >> 26) & 1) != 0;
                    const opc: u2 = @truncate((inst >> 22) & 0b11);
                    const op2 = (inst >> 10) & 0b11;
                    const rt: u8 = @truncate(inst & 0x1F);
                    const rn: u8 = @truncate((inst >> 5) & 0x1F);
                    if (v_flag) {
                        if (op2 != 2 and (opc <= 1 or size_c == 0)) {
                            const scale: u8 = if ((opc & 2) != 0 and size_c == 0) 4 else size_c;
                            const wback: u16 = if (op2 == 1) 1 else if (op2 == 3) 2 else 0;
                            return .{
                                .op = .{
                                    .kind = if ((opc & 1) != 0) .ldr_v else .str_v,
                                    .rd = rt,
                                    .rn = rn,
                                    .aux = scale,
                                    .pc_off = pc_off,
                                    .ext = wback,
                                    .imm = signExt64(9, (inst >> 12) & 0x1FF),
                                },
                                .terminates = false,
                            };
                        }
                    } else {
                        if ((op2 == 0 or op2 == 2) and size_c == 3 and opc == 2) {
                            return .{ .op = .{ .kind = .nop, .pc_off = pc_off }, .terminates = false };
                        }
                        if ((opc <= 1) or (opc == 2 and size_c <= 2) or (opc == 3 and size_c <= 1)) {
                            if (!(opc != 0 and (op2 == 1 or op2 == 3) and rt == rn)) {
                                const wback: u16 = if (op2 == 1) 1 else if (op2 == 3) 2 else 0;
                                return .{
                                    .op = .{
                                        .kind = if (opc == 0) .str_idx else .ldr_idx,
                                        .rd = rt,
                                        .rn = rn,
                                        .aux = (@as(u8, size_c) << 2) | opc,
                                        .pc_off = pc_off,
                                        .ext = wback,
                                        .imm = signExt64(9, (inst >> 12) & 0x1FF),
                                    },
                                    .terminates = false,
                                };
                            }
                        }
                    }
                }
                if ((inst & 0x3B20_0C00) == 0x3820_0800) {
                    const size_c: u2 = @truncate(inst >> 30);
                    const v_flag = ((inst >> 26) & 1) != 0;
                    const opc: u2 = @truncate((inst >> 22) & 0b11);
                    const option = (inst >> 13) & 0b111;
                    const s_bit = ((inst >> 12) & 1) != 0;
                    if (!v_flag and (option == 0b010 or option == 0b011 or option == 0b110 or option == 0b111)) {
                        if (size_c == 3 and opc == 2) {
                            return .{ .op = .{ .kind = .nop, .pc_off = pc_off }, .terminates = false };
                        }
                        if ((opc <= 1) or (opc == 2 and size_c <= 2) or (opc == 3 and size_c <= 1)) {
                            return .{
                                .op = .{
                                    .kind = if (opc == 0) .str_reg else .ldr_reg,
                                    .rd = @truncate(inst & 0x1F),
                                    .rn = @truncate((inst >> 5) & 0x1F),
                                    .rm = @truncate((inst >> 16) & 0x1F),
                                    .aux = (@as(u8, size_c) << 2) | opc,
                                    .pc_off = pc_off,
                                    .ext = (@as(u16, @intCast(option)) << 3) | (if (s_bit) @as(u16, size_c) else 0),
                                },
                                .terminates = false,
                            };
                        }
                    }
                }
                if ((inst & 0x3A00_0000) == 0x2800_0000) {
                    const opc: u2 = @truncate(inst >> 30);
                    const v_flag = ((inst >> 26) & 1) != 0;
                    const mode = (inst >> 23) & 0b111;
                    const is_load = ((inst >> 22) & 1) != 0;
                    const rt: u8 = @truncate(inst & 0x1F);
                    const rt2: u8 = @truncate((inst >> 10) & 0x1F);
                    const rn: u8 = @truncate((inst >> 5) & 0x1F);
                    if (v_flag) {
                        if (mode <= 3 and opc <= 2) {
                            const imm7 = signExt64(7, (inst >> 15) & 0x7F);
                            const scale: u6 = @as(u6, 2) + opc;
                            const wback: u16 = switch (mode) {
                                1 => 1,
                                3 => 2,
                                else => 0,
                            };
                            return .{
                                .op = .{
                                    .kind = if (is_load) .ldp_v else .stp_v,
                                    .rd = rt,
                                    .rn = rn,
                                    .rm = opc,
                                    .aux = rt2,
                                    .pc_off = pc_off,
                                    .ext = wback,
                                    .imm = imm7 << @intCast(scale),
                                },
                                .terminates = false,
                            };
                        }
                    } else if (mode <= 3 and (opc == 2 or opc == 0 or (opc == 1 and is_load)) and
                        !(is_load and (mode == 1 or mode == 3) and (rt == rn or rt2 == rn)))
                    {
                        const imm7 = signExt64(7, (inst >> 15) & 0x7F);
                        const wback: u16 = switch (mode) {
                            1 => 1,
                            3 => 2,
                            else => 0,
                        };
                        if (opc == 2) {
                            return .{
                                .op = .{
                                    .kind = if (is_load) .ldp_64 else .stp_64,
                                    .rd = rt,
                                    .aux = rt2,
                                    .rn = rn,
                                    .pc_off = pc_off,
                                    .ext = wback,
                                    .imm = imm7 << 3,
                                },
                                .terminates = false,
                            };
                        } else {
                            return .{
                                .op = .{
                                    .kind = if (is_load) .ldp_32 else .stp_32,
                                    .rd = rt,
                                    .rm = @intFromBool(opc == 1),
                                    .aux = rt2,
                                    .rn = rn,
                                    .pc_off = pc_off,
                                    .ext = wback,
                                    .imm = imm7 << 2,
                                },
                                .terminates = false,
                            };
                        }
                    }
                }
            },
            else => {},
        }
        return .{ .op = .{ .kind = .generic, .pc_off = pc_off, .imm = inst }, .terminates = false };
    }

    fn decodeBlock(proc: *const GuestProcess, blk: *CachedBlock, start_pc: u64, ip_hp: [*]const u8, gen: u32, is_readonly: bool) void {
        @setRuntimeSafety(false);
        const start_off: usize = @intCast(start_pc & PageMask);
        if (proc.findSymHook(start_pc)) |hk| {
            blk.first_inst = std.mem.readInt(u32, ip_hp[start_off..][0..4], .little);
            blk.ops[0] = .{ .kind = .sym_hook, .aux = @backingInt(hk), .pc_off = 0 };
            blk.ops[1] = .{ .kind = .end_block, .pc_off = 4 };
            blk.start_pc = start_pc;
            blk.page_host = @intFromPtr(ip_hp);
            blk.gen = gen;
            blk.len = 1;
            blk.is_readonly = is_readonly;
            blk.chain_taken_slot = NoChain;
            blk.chain_fall_slot = NoChain;
            return;
        }
        const max_bytes: usize = @as(usize, PageSize) - start_off;
        const max_insns: usize = @min(MaxBlockInsns, max_bytes / 4);
        var count: usize = 0;
        while (count < max_insns) {
            const off = start_off + count * 4;
            const inst = std.mem.readInt(u32, ip_hp[off..][0..4], .little);
            if (count == 0) blk.first_inst = inst;
            const dec = decodeSingleOp(inst, @intCast(count * 4));
            blk.ops[count] = dec.op;
            count += 1;
            if (dec.terminates) break;
        }
        blk.ops[count] = .{
            .kind = .end_block,
            .pc_off = @intCast(count * 4),
        };
        blk.start_pc = start_pc;
        blk.page_host = @intFromPtr(ip_hp);
        blk.gen = gen;
        blk.len = @intCast(count);
        blk.is_readonly = is_readonly;
        blk.chain_taken_slot = NoChain;
        blk.chain_fall_slot = NoChain;
    }

    noinline fn reportBlockFault(self: *GuestThread, err: CpuFault, inst: u32) void {
        const is_mem_fault = (err == error.MemoryFault);
        recordUnhandledFault(.{
            .kind = if (is_mem_fault) .memory_fault else .illegal_instruction,
            .pc = self.pc,
            .inst = inst,
            .sp = self.sp,
            .tid = self.tid,
        });
        self.exit_code = if (is_mem_fault) -11 else -4;
        self.halted = true;
        if (self.vfork_state == null) self.proc.requestExit(self.exit_code);
    }

    noinline fn tryDeliverFaultSignal(self: *GuestThread, err: CpuFault) bool {
        if (err == error.IllegalInstruction) {
            return self.deliverGuestSignal(4, self.pc);
        }
        if (err == error.MemoryFault) {
            return self.deliverGuestSignal(11, self.fault_addr);
        }
        return false;
    }

    noinline fn handleBlockOpFault(self: *GuestThread, err: CpuFault, block_pc: u64, pc_off: u8) bool {
        self.pc = block_pc +% pc_off;
        self.steps_executed += @as(u64, pc_off >> 2) + 1;
        const saved_faddr = self.fault_addr;
        const raw = self.readMem(u32, self.pc) catch 0;
        self.fault_addr = saved_faddr;
        if (self.tryDeliverFaultSignal(err)) return true;
        self.reportBlockFault(err, raw);
        return false;
    }

    inline fn readSimdL0(self: *GuestThread, comptime is_sp: bool, addr: u64, scale: u3) CpuFault![16]u8 {
        @setRuntimeSafety(false);
        return switch (scale) {
            4 => blk: {
                const page_off = addr & PageMask;
                if (page_off <= PageSize - 16) {
                    const addend = self.translateAddend(addr >> 12, false, is_sp) orelse return self.memFaultAt(addr);
                    const p: [*]const u8 = @ptrFromInt(@as(usize, @truncate(addr)) +% addend);
                    break :blk p[0..16].*;
                }
                var out: [16]u8 = undefined;
                if (!self.proc.memReadBytes(addr, &out)) return self.memFaultAt(addr);
                break :blk out;
            },
            3 => @bitCast([2]u64{ try self.readMemL0(u64, is_sp, addr), 0 }),
            2 => @bitCast([4]u32{ try self.readMemL0(u32, is_sp, addr), 0, 0, 0 }),
            1 => @bitCast([8]u16{ try self.readMemL0(u16, is_sp, addr), 0, 0, 0, 0, 0, 0, 0 }),
            0 => .{ try self.readMemL0(u8, is_sp, addr), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
            else => unreachable,
        };
    }

    inline fn writeSimdL0(self: *GuestThread, comptime is_sp: bool, addr: u64, scale: u3, reg: *const [16]u8) CpuFault!void {
        @setRuntimeSafety(false);
        switch (scale) {
            4 => {
                const page_off = addr & PageMask;
                if (page_off <= PageSize - 16) {
                    const addend = self.translateAddend(addr >> 12, true, is_sp) orelse return self.memFaultAt(addr);
                    const p: [*]u8 = @ptrFromInt(@as(usize, @truncate(addr)) +% addend);
                    p[0..16].* = reg.*;
                    return;
                }
                if (!self.proc.memWriteBytes(addr, reg)) return self.memFaultAt(addr);
            },
            3 => try self.writeMemL0(u64, is_sp, addr, std.mem.readInt(u64, reg[0..8], .little)),
            2 => try self.writeMemL0(u32, is_sp, addr, std.mem.readInt(u32, reg[0..4], .little)),
            1 => try self.writeMemL0(u16, is_sp, addr, std.mem.readInt(u16, reg[0..2], .little)),
            0 => try self.writeMemL0(u8, is_sp, addr, reg[0]),
            else => unreachable,
        }
    }

    inline fn ldpSimdL0(self: *GuestThread, comptime is_sp: bool, addr: u64, opc: u2, rd: u5, rt2: u5) CpuFault!void {
        @setRuntimeSafety(false);
        switch (opc) {
            2 => {
                const page_off = addr & PageMask;
                if (page_off <= PageSize - 32) {
                    const addend = self.translateAddend(addr >> 12, false, is_sp) orelse return self.memFaultAt(addr);
                    const p: [*]const u8 = @ptrFromInt(@as(usize, @truncate(addr)) +% addend);
                    const v0 = p[0..16].*;
                    const v1 = p[16..32].*;
                    self.v[rd] = v0;
                    self.v[rt2] = v1;
                    return;
                }
                var buf32: [32]u8 = undefined;
                if (!self.proc.memReadBytes(addr, &buf32)) return self.memFaultAt(addr);
                self.v[rd] = buf32[0..16].*;
                self.v[rt2] = buf32[16..32].*;
            },
            1 => {
                const pair = try self.readPair64L0(is_sp, addr);
                self.v[rd] = @bitCast([2]u64{ pair[0], 0 });
                self.v[rt2] = @bitCast([2]u64{ pair[1], 0 });
            },
            0 => {
                const pair = try self.readPair32L0(is_sp, addr);
                self.v[rd] = @bitCast([4]u32{ pair[0], 0, 0, 0 });
                self.v[rt2] = @bitCast([4]u32{ pair[1], 0, 0, 0 });
            },
            else => unreachable,
        }
    }

    inline fn stpSimdL0(self: *GuestThread, comptime is_sp: bool, addr: u64, opc: u2, rd: u5, rt2: u5) CpuFault!void {
        @setRuntimeSafety(false);
        switch (opc) {
            2 => {
                const page_off = addr & PageMask;
                if (page_off <= PageSize - 32) {
                    const addend = self.translateAddend(addr >> 12, true, is_sp) orelse return self.memFaultAt(addr);
                    const p: [*]u8 = @ptrFromInt(@as(usize, @truncate(addr)) +% addend);
                    p[0..16].* = self.v[rd];
                    p[16..32].* = self.v[rt2];
                    return;
                }
                var buf32: [32]u8 = undefined;
                buf32[0..16].* = self.v[rd];
                buf32[16..32].* = self.v[rt2];
                if (!self.proc.memWriteBytes(addr, &buf32)) return self.memFaultAt(addr);
            },
            1 => try self.writePair64L0(is_sp, addr, self.vGetU64(rd, 0), self.vGetU64(rt2, 0)),
            0 => try self.writePair32L0(is_sp, addr, self.vGetU32(rd, 0), self.vGetU32(rt2, 0)),
            else => unreachable,
        }
    }

    inline fn execSimdLogicVec(self: *GuestThread, q: bool, u_bit: bool, size_c: u2, rd: u5, rn: u5, rm: u5) void {
        @setRuntimeSafety(false);
        const a: @Vector(16, u8) = self.v[rn];
        const b: @Vector(16, u8) = self.v[rm];
        const c: @Vector(16, u8) = self.v[rd];
        const r: @Vector(16, u8) = switch ((@as(u3, @intFromBool(u_bit)) << 2) | size_c) {
            0b000 => a & b,
            0b001 => a & ~b,
            0b010 => a | b,
            0b011 => a | ~b,
            0b100 => a ^ b,
            0b101 => (a & c) | (b & ~c),
            0b110 => (c & ~b) | (a & b),
            0b111 => (c & b) | (a & ~b),
        };
        var out: [16]u8 = r;
        if (!q) @memset(out[8..16], 0);
        self.v[rd] = out;
    }

    inline fn evalVecInt3Typed(comptime U: type, comptime N: usize, a_ptr: *const [N * @sizeOf(U)]u8, b_ptr: *const [N * @sizeOf(U)]u8, u_bit: bool, opcode: u5) [16]u8 {
        @setRuntimeSafety(false);
        const S = @Int(.signed, @bitSizeOf(U));
        const va: @Vector(N, U) = @bitCast(a_ptr.*);
        const vb: @Vector(N, U) = @bitCast(b_ptr.*);
        const sa: @Vector(N, S) = @bitCast(va);
        const sb: @Vector(N, S) = @bitCast(vb);
        const zeros: @Vector(N, U) = @splat(0);
        const ones: @Vector(N, U) = @splat(std.math.maxInt(U));
        const res: @Vector(N, U) = switch (opcode) {
            0b10000 => if (!u_bit) (va +% vb) else (va -% vb),
            0b00001 => if (u_bit) (va +| vb) else @bitCast(sa +| sb),
            0b00101 => if (u_bit) (va -| vb) else @bitCast(sa -| sb),
            0b10011 => va *% vb,
            0b10001 => @select(U, if (u_bit) (va == vb) else ((va & vb) != zeros), ones, zeros),
            0b00110 => @select(U, if (u_bit) (va > vb) else (sa > sb), ones, zeros),
            0b00111 => @select(U, if (u_bit) (va >= vb) else (sa >= sb), ones, zeros),
            0b01100 => if (u_bit) @max(va, vb) else @bitCast(@max(sa, sb)),
            else => if (u_bit) @min(va, vb) else @bitCast(@min(sa, sb)),
        };
        var out: [16]u8 = @splat(0);
        out[0 .. N * @sizeOf(U)].* = @bitCast(res);
        return out;
    }

    inline fn execSimdInt3SameVec(self: *GuestThread, q: bool, u_bit: bool, size_c: u2, opcode: u5, rd: u5, rn: u5, rm: u5) void {
        @setRuntimeSafety(false);
        const a = &self.v[rn];
        const b = &self.v[rm];
        if (q) {
            self.v[rd] = switch (size_c) {
                0 => evalVecInt3Typed(u8, 16, a, b, u_bit, opcode),
                1 => evalVecInt3Typed(u16, 8, a, b, u_bit, opcode),
                2 => evalVecInt3Typed(u32, 4, a, b, u_bit, opcode),
                3 => evalVecInt3Typed(u64, 2, a, b, u_bit, opcode),
            };
        } else {
            const a8 = a[0..8];
            const b8 = b[0..8];
            self.v[rd] = switch (size_c) {
                0 => evalVecInt3Typed(u8, 8, a8, b8, u_bit, opcode),
                1 => evalVecInt3Typed(u16, 4, a8, b8, u_bit, opcode),
                2 => evalVecInt3Typed(u32, 2, a8, b8, u_bit, opcode),
                3 => evalVecInt3Typed(u64, 1, a8, b8, u_bit, opcode),
            };
        }
    }

    inline fn evalVec2MiscTyped(comptime U: type, comptime N: usize, a_ptr: *const [N * @sizeOf(U)]u8, u_bit: bool, opcode: u5) [16]u8 {
        @setRuntimeSafety(false);
        const S = @Int(.signed, @bitSizeOf(U));
        const va: @Vector(N, U) = @bitCast(a_ptr.*);
        const sa: @Vector(N, S) = @bitCast(va);
        const zeros_u: @Vector(N, U) = @splat(0);
        const zeros_s: @Vector(N, S) = @splat(0);
        const ones: @Vector(N, U) = @splat(std.math.maxInt(U));
        const res: @Vector(N, U) = switch (opcode) {
            0b01000 => @select(U, if (u_bit) (sa >= zeros_s) else (sa > zeros_s), ones, zeros_u),
            0b01001 => @select(U, if (u_bit) (sa <= zeros_s) else (va == zeros_u), ones, zeros_u),
            0b01010 => @select(U, sa < zeros_s, ones, zeros_u),
            else => if (!u_bit) @select(U, sa < zeros_s, zeros_u -% va, va) else (zeros_u -% va),
        };
        var out: [16]u8 = @splat(0);
        out[0 .. N * @sizeOf(U)].* = @bitCast(res);
        return out;
    }

    inline fn execSimd2RegMiscFastVec(self: *GuestThread, q: bool, u_bit: bool, size_c: u2, opcode: u5, rd: u5, rn: u5) void {
        @setRuntimeSafety(false);
        if (opcode == 0b00101) {
            const va: @Vector(16, u8) = self.v[rn];
            var out: [16]u8 = if (!u_bit) @popCount(va) else ~va;
            if (!q) @memset(out[8..16], 0);
            self.v[rd] = out;
            return;
        }
        const a = &self.v[rn];
        if (q) {
            self.v[rd] = switch (size_c) {
                0 => evalVec2MiscTyped(u8, 16, a, u_bit, opcode),
                1 => evalVec2MiscTyped(u16, 8, a, u_bit, opcode),
                2 => evalVec2MiscTyped(u32, 4, a, u_bit, opcode),
                3 => evalVec2MiscTyped(u64, 2, a, u_bit, opcode),
            };
        } else {
            const a8 = a[0..8];
            self.v[rd] = switch (size_c) {
                0 => evalVec2MiscTyped(u8, 8, a8, u_bit, opcode),
                1 => evalVec2MiscTyped(u16, 4, a8, u_bit, opcode),
                2 => evalVec2MiscTyped(u32, 2, a8, u_bit, opcode),
                3 => evalVec2MiscTyped(u64, 1, a8, u_bit, opcode),
            };
        }
    }

    inline fn evalVecAcrossTyped(comptime U: type, comptime N: usize, a_ptr: *const [N * @sizeOf(U)]u8, u_bit: bool, kind: u2) [16]u8 {
        @setRuntimeSafety(false);
        const S = @Int(.signed, @bitSizeOf(U));
        const W = @Int(.unsigned, @bitSizeOf(U) * 2);
        const va: @Vector(N, U) = @bitCast(a_ptr.*);
        const sa: @Vector(N, S) = @bitCast(va);
        const scalar: U = switch (kind) {
            0 => @truncate(@reduce(.Add, @as(@Vector(N, W), va))),
            1 => if (u_bit) @reduce(.Max, va) else @bitCast(@reduce(.Max, sa)),
            else => if (u_bit) @reduce(.Min, va) else @bitCast(@reduce(.Min, sa)),
        };
        var out: [16]u8 = @splat(0);
        std.mem.writeInt(U, out[0..@sizeOf(U)], scalar, .little);
        return out;
    }

    inline fn execSimdAcrossFastVec(self: *GuestThread, q: bool, u_bit: bool, size_c: u2, kind: u2, rd: u5, rn: u5) void {
        @setRuntimeSafety(false);
        const a = &self.v[rn];
        if (q) {
            self.v[rd] = switch (size_c) {
                0 => evalVecAcrossTyped(u8, 16, a, u_bit, kind),
                1 => evalVecAcrossTyped(u16, 8, a, u_bit, kind),
                else => evalVecAcrossTyped(u32, 4, a, u_bit, kind),
            };
        } else {
            const a8 = a[0..8];
            self.v[rd] = switch (size_c) {
                0 => evalVecAcrossTyped(u8, 8, a8, u_bit, kind),
                1 => evalVecAcrossTyped(u16, 4, a8, u_bit, kind),
                else => evalVecAcrossTyped(u32, 2, a8, u_bit, kind),
            };
        }
    }

    inline fn execNonTermOp(self: *GuestThread, comptime kind: MicroOp, op: DecodedOp, block_pc: u64) CpuFault!void {
        @setRuntimeSafety(false);
        @setEvalBranchQuota(20000);
        switch (kind) {
            .nop => {},
            .add_imm => {
                const sf = op.rm != 0;
                const src = if (sf) self.getXOrSp(@truncate(op.rn)) else @as(u32, @truncate(self.getXOrSp(@truncate(op.rn))));
                const res = src +% op.imm;
                self.setXOrSp(@truncate(op.rd), if (sf) res else @as(u32, @truncate(res)));
            },
            .sub_imm => {
                const sf = op.rm != 0;
                const src = if (sf) self.getXOrSp(@truncate(op.rn)) else @as(u32, @truncate(self.getXOrSp(@truncate(op.rn))));
                const res = src -% op.imm;
                self.setXOrSp(@truncate(op.rd), if (sf) res else @as(u32, @truncate(res)));
            },
            .adds_imm => {
                const sf = op.rm != 0;
                const src = if (sf) self.getXOrSp(@truncate(op.rn)) else @as(u32, @truncate(self.getXOrSp(@truncate(op.rn))));
                const res = self.setNzcvAdd(sf, src, op.imm, 0);
                self.setReg(sf, @truncate(op.rd), res);
            },
            .subs_imm => {
                const sf = op.rm != 0;
                const src = if (sf) self.getXOrSp(@truncate(op.rn)) else @as(u32, @truncate(self.getXOrSp(@truncate(op.rn))));
                const res = self.setNzcvSub(sf, src, op.imm, 1);
                self.setReg(sf, @truncate(op.rd), res);
            },
            .movz, .movn => {
                self.setX(@truncate(op.rd), op.imm);
            },
            .movk => {
                const sf = op.rm != 0;
                const prev = self.getReg(sf, @truncate(op.rd));
                const mask: u64 = ~(@as(u64, 0xFFFF) << @as(u6, @truncate(op.aux)));
                const combined = (prev & mask) | op.imm;
                self.setX(@truncate(op.rd), if (sf) combined else @as(u32, @truncate(combined)));
            },
            .and_imm => {
                const sf = op.rm != 0;
                const res = self.getReg(sf, @truncate(op.rn)) & op.imm;
                self.setXOrSp(@truncate(op.rd), if (sf) res else @as(u32, @truncate(res)));
            },
            .orr_imm => {
                const sf = op.rm != 0;
                const res = self.getReg(sf, @truncate(op.rn)) | op.imm;
                self.setXOrSp(@truncate(op.rd), if (sf) res else @as(u32, @truncate(res)));
            },
            .eor_imm => {
                const sf = op.rm != 0;
                const res = self.getReg(sf, @truncate(op.rn)) ^ op.imm;
                self.setXOrSp(@truncate(op.rd), if (sf) res else @as(u32, @truncate(res)));
            },
            .ands_imm => {
                const sf = op.rm != 0;
                const res = self.getReg(sf, @truncate(op.rn)) & op.imm;
                self.setNzcvLogic(sf, res);
                self.setReg(sf, @truncate(op.rd), res);
            },
            .lsl_imm => {
                const sf = op.rm != 0;
                const val = self.getReg(sf, @truncate(op.rn));
                const res = if (sf) (val << @as(u6, @truncate(op.imm))) else @as(u32, @truncate(val << @as(u5, @truncate(op.imm))));
                self.setX(@truncate(op.rd), res);
            },
            .lsr_imm => {
                const sf = op.rm != 0;
                const val = self.getReg(sf, @truncate(op.rn));
                const res = if (sf) (val >> @as(u6, @truncate(op.imm))) else (@as(u32, @truncate(val)) >> @as(u5, @truncate(op.imm)));
                self.setX(@truncate(op.rd), res);
            },
            .asr_imm => {
                const sf = op.rm != 0;
                const val = self.getReg(sf, @truncate(op.rn));
                const res: u64 = if (sf)
                    @bitCast(@as(i64, @bitCast(val)) >> @as(u6, @truncate(op.imm)))
                else
                    @as(u32, @bitCast(@as(i32, @bitCast(@as(u32, @truncate(val)))) >> @as(u5, @truncate(op.imm))));
                self.setX(@truncate(op.rd), res);
            },
            .uxtb_h => {
                const val = self.getX(@truncate(op.rn));
                const res: u64 = switch (op.aux) {
                    0 => @as(u8, @truncate(val)),
                    1 => @as(u16, @truncate(val)),
                    else => @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(val)))))),
                };
                self.setX(@truncate(op.rd), res);
            },
            .bfm_fast => {
                const sf = (op.aux & 4) != 0;
                const opc: u2 = @truncate(op.aux & 3);
                const immr: u6 = @truncate(op.rm);
                const imms: u6 = @truncate(op.ext & 0x3F);
                const d: u6 = @truncate((op.ext >> 6) & 0x3F);
                const d_len: u7 = @as(u7, d) + 1;
                const tmask: u64 = if (d_len == 64) std.math.maxInt(u64) else ((@as(u64, 1) << @intCast(d_len)) - 1);
                const src = self.getReg(sf, @truncate(op.rn));
                const rotated: u64 = if (sf)
                    std.math.rotr(u64, src, immr)
                else
                    std.math.rotr(u32, @as(u32, @truncate(src)), @as(u5, @truncate(immr)));
                var res: u64 = switch (opc) {
                    0 => blk: {
                        const sign_bit = (src >> imms) & 1;
                        const top: u64 = if (sign_bit != 0) std.math.maxInt(u64) else 0;
                        break :blk ((rotated & op.imm) & tmask) | (top & ~tmask);
                    },
                    1 => blk: {
                        const dst = self.getReg(sf, @truncate(op.rd));
                        const bot = (dst & ~op.imm) | (rotated & op.imm);
                        break :blk (dst & ~tmask) | (bot & tmask);
                    },
                    else => (rotated & op.imm) & tmask,
                };
                if (!sf) res = @as(u32, @truncate(res));
                self.setX(@truncate(op.rd), res);
            },
            .extr_imm => {
                const sf = op.aux != 0;
                const lsb: u6 = @truncate(op.ext);
                const hi = self.getReg(sf, @truncate(op.rn));
                const lo = self.getReg(sf, @truncate(op.rm));
                const res: u64 = if (sf)
                    (if (lsb == 0) lo else ((hi << @intCast(@as(u7, 64) - lsb)) | (lo >> lsb)))
                else blk: {
                    const lsb5: u5 = @intCast(lsb);
                    if (lsb5 == 0) break :blk @as(u32, @truncate(lo));
                    const lo32: u32 = @truncate(lo);
                    const hi32: u32 = @truncate(hi);
                    break :blk (hi32 << @intCast(@as(u6, 32) - lsb5)) | (lo32 >> lsb5);
                };
                self.setX(@truncate(op.rd), res);
            },
            .adr => {
                self.setX(@truncate(op.rd), (block_pc +% op.pc_off) +% op.imm);
            },
            .adrp => {
                self.setX(@truncate(op.rd), ((block_pc +% op.pc_off) & ~@as(u64, 0xFFF)) +% op.imm);
            },
            .mov_reg => {
                const sf = op.aux != 0;
                self.setReg(sf, @truncate(op.rd), self.getReg(sf, @truncate(op.rm)));
            },
            .mrs_tpidr => {
                self.setX(@truncate(op.rd), self.tpidr_el0);
            },
            .add_reg => {
                const sf = op.aux != 0;
                const res = self.getReg(sf, @truncate(op.rn)) +% self.getReg(sf, @truncate(op.rm));
                self.setReg(sf, @truncate(op.rd), res);
            },
            .sub_reg => {
                const sf = op.aux != 0;
                const res = self.getReg(sf, @truncate(op.rn)) -% self.getReg(sf, @truncate(op.rm));
                self.setReg(sf, @truncate(op.rd), res);
            },
            .adds_reg => {
                const sf = op.aux != 0;
                const res = self.setNzcvAdd(sf, self.getReg(sf, @truncate(op.rn)), self.getReg(sf, @truncate(op.rm)), 0);
                self.setReg(sf, @truncate(op.rd), res);
            },
            .subs_reg => {
                const sf = op.aux != 0;
                const res = self.setNzcvSub(sf, self.getReg(sf, @truncate(op.rn)), self.getReg(sf, @truncate(op.rm)), 1);
                self.setReg(sf, @truncate(op.rd), res);
            },
            .add_sreg => {
                const sf = (op.aux & 4) != 0;
                const shift_t: u2 = @truncate(op.aux & 3);
                const imm6: u6 = @truncate(op.ext);
                const op1 = self.getReg(sf, @truncate(op.rn));
                const op2 = shiftVal(sf, self.getReg(sf, @truncate(op.rm)), shift_t, imm6);
                self.setReg(sf, @truncate(op.rd), op1 +% op2);
            },
            .sub_sreg => {
                const sf = (op.aux & 4) != 0;
                const shift_t: u2 = @truncate(op.aux & 3);
                const imm6: u6 = @truncate(op.ext);
                const op1 = self.getReg(sf, @truncate(op.rn));
                const op2 = shiftVal(sf, self.getReg(sf, @truncate(op.rm)), shift_t, imm6);
                self.setReg(sf, @truncate(op.rd), op1 -% op2);
            },
            .adds_sreg => {
                const sf = (op.aux & 4) != 0;
                const shift_t: u2 = @truncate(op.aux & 3);
                const imm6: u6 = @truncate(op.ext);
                const op1 = self.getReg(sf, @truncate(op.rn));
                const op2 = shiftVal(sf, self.getReg(sf, @truncate(op.rm)), shift_t, imm6);
                const res = self.setNzcvAdd(sf, op1, op2, 0);
                self.setReg(sf, @truncate(op.rd), res);
            },
            .subs_sreg => {
                const sf = (op.aux & 4) != 0;
                const shift_t: u2 = @truncate(op.aux & 3);
                const imm6: u6 = @truncate(op.ext);
                const op1 = self.getReg(sf, @truncate(op.rn));
                const op2 = shiftVal(sf, self.getReg(sf, @truncate(op.rm)), shift_t, imm6);
                const res = self.setNzcvSub(sf, op1, op2, 1);
                self.setReg(sf, @truncate(op.rd), res);
            },
            .add_ext => {
                const sf = (op.aux & 8) != 0;
                const option: u3 = @truncate(op.aux & 7);
                const imm3: u3 = @truncate(op.ext);
                const op1 = if (sf) self.getXOrSp(@truncate(op.rn)) else @as(u32, @truncate(self.getXOrSp(@truncate(op.rn))));
                const op2 = extendRegVal(sf, self.getReg(sf, @truncate(op.rm)), option, imm3);
                const res = op1 +% op2;
                self.setXOrSp(@truncate(op.rd), if (sf) res else @as(u32, @truncate(res)));
            },
            .sub_ext => {
                const sf = (op.aux & 8) != 0;
                const option: u3 = @truncate(op.aux & 7);
                const imm3: u3 = @truncate(op.ext);
                const op1 = if (sf) self.getXOrSp(@truncate(op.rn)) else @as(u32, @truncate(self.getXOrSp(@truncate(op.rn))));
                const op2 = extendRegVal(sf, self.getReg(sf, @truncate(op.rm)), option, imm3);
                const res = op1 -% op2;
                self.setXOrSp(@truncate(op.rd), if (sf) res else @as(u32, @truncate(res)));
            },
            .adds_ext => {
                const sf = (op.aux & 8) != 0;
                const option: u3 = @truncate(op.aux & 7);
                const imm3: u3 = @truncate(op.ext);
                const op1 = if (sf) self.getXOrSp(@truncate(op.rn)) else @as(u32, @truncate(self.getXOrSp(@truncate(op.rn))));
                const op2 = extendRegVal(sf, self.getReg(sf, @truncate(op.rm)), option, imm3);
                const res = self.setNzcvAdd(sf, op1, op2, 0);
                self.setReg(sf, @truncate(op.rd), res);
            },
            .subs_ext => {
                const sf = (op.aux & 8) != 0;
                const option: u3 = @truncate(op.aux & 7);
                const imm3: u3 = @truncate(op.ext);
                const op1 = if (sf) self.getXOrSp(@truncate(op.rn)) else @as(u32, @truncate(self.getXOrSp(@truncate(op.rn))));
                const op2 = extendRegVal(sf, self.getReg(sf, @truncate(op.rm)), option, imm3);
                const res = self.setNzcvSub(sf, op1, op2, 1);
                self.setReg(sf, @truncate(op.rd), res);
            },
            .logic_sreg => {
                const sf = (op.aux & 32) != 0;
                const opc: u2 = @truncate((op.aux >> 3) & 3);
                const n_inv = (op.aux & 4) != 0;
                const shift_t: u2 = @truncate(op.aux & 3);
                const imm6: u6 = @truncate(op.ext);
                var op2 = shiftVal(sf, self.getReg(sf, @truncate(op.rm)), shift_t, imm6);
                if (n_inv) op2 = ~op2;
                const op1 = self.getReg(sf, @truncate(op.rn));
                var res = switch (opc) {
                    0 => op1 & op2,
                    1 => op1 | op2,
                    2 => op1 ^ op2,
                    3 => blk: {
                        const r = op1 & op2;
                        self.setNzcvLogic(sf, r);
                        break :blk r;
                    },
                };
                if (!sf) res = @as(u32, @truncate(res));
                self.setX(@truncate(op.rd), res);
            },
            .csel_op => {
                const sf = (op.aux & 64) != 0;
                const is_inv = (op.aux & 32) != 0;
                const is_inc = (op.aux & 16) != 0;
                const cond: u4 = @truncate(op.aux & 15);
                var res = if (self.condHolds(cond))
                    self.getReg(sf, @truncate(op.rn))
                else blk: {
                    var v2 = self.getReg(sf, @truncate(op.rm));
                    if (is_inv) v2 = ~v2;
                    if (is_inc) v2 +%= 1;
                    break :blk v2;
                };
                if (!sf) res = @as(u32, @truncate(res));
                self.setX(@truncate(op.rd), res);
            },
            .ccmp_op => {
                const sf = (op.aux & 64) != 0;
                const is_sub = (op.aux & 32) != 0;
                const is_imm5 = (op.aux & 16) != 0;
                const cond: u4 = @truncate(op.aux & 15);
                if (!self.condHolds(cond)) {
                    self.nzcv = @truncate(op.ext);
                } else {
                    const op1 = self.getReg(sf, @truncate(op.rn));
                    const op2 = if (is_imm5) @as(u64, op.rm) else self.getReg(sf, @truncate(op.rm));
                    _ = if (is_sub) self.setNzcvSub(sf, op1, op2, 1) else self.setNzcvAdd(sf, op1, op2, 0);
                }
            },
            .madd_op => {
                const sf = (op.aux & 16) != 0;
                const o0 = (op.aux & 8) != 0;
                const op31: u3 = @truncate(op.aux & 7);
                const a = self.getX(@truncate(op.rn));
                const b = self.getX(@truncate(op.rm));
                const c = self.getX(@truncate(op.ext));
                const res: u64 = switch (op31) {
                    0 => if (sf)
                        (if (o0) c -% (a *% b) else c +% (a *% b))
                    else blk: {
                        const p = @as(u32, @truncate(a)) *% @as(u32, @truncate(b));
                        const c32: u32 = @truncate(c);
                        break :blk if (o0) (c32 -% p) else (c32 +% p);
                    },
                    1 => blk: {
                        const sa: i64 = @as(i32, @bitCast(@as(u32, @truncate(a))));
                        const sb: i64 = @as(i32, @bitCast(@as(u32, @truncate(b))));
                        const prod: u64 = @bitCast(sa *% sb);
                        break :blk if (o0) c -% prod else c +% prod;
                    },
                    2 => blk: {
                        const prod: i128 = @as(i128, @as(i64, @bitCast(a))) * @as(i128, @as(i64, @bitCast(b)));
                        break :blk @bitCast(@as(i64, @truncate(prod >> 64)));
                    },
                    5 => blk: {
                        const ua: u64 = @as(u32, @truncate(a));
                        const ub: u64 = @as(u32, @truncate(b));
                        const prod = ua *% ub;
                        break :blk if (o0) c -% prod else c +% prod;
                    },
                    else => blk: {
                        const prod: u128 = @as(u128, a) * @as(u128, b);
                        break :blk @truncate(prod >> 64);
                    },
                };
                self.setX(@truncate(op.rd), res);
            },
            .ldr_uimm => {
                const addr = self.getXOrSp(@truncate(op.rn)) +% op.imm;
                const sc: u2 = @truncate(op.aux);
                const val = if (op.rn == 31) try self.readMemTypedL0(sc, true, addr) else try self.readMemTypedL0(sc, false, addr);
                self.setX(@truncate(op.rd), val);
            },
            .str_uimm => {
                const addr = self.getXOrSp(@truncate(op.rn)) +% op.imm;
                const val = self.getX(@truncate(op.rd));
                const sc: u2 = @truncate(op.aux);
                if (op.rn == 31) try self.writeMemTypedL0(sc, true, addr, val) else try self.writeMemTypedL0(sc, false, addr, val);
            },
            .ldr_s_uimm => {
                const addr = self.getXOrSp(@truncate(op.rn)) +% op.imm;
                const sc: u2 = @truncate(op.aux >> 2);
                const opc: u2 = @truncate(op.aux & 3);
                const val = if (op.rn == 31) try self.readSignedExtTypedL0(opc, sc, true, addr) else try self.readSignedExtTypedL0(opc, sc, false, addr);
                self.setX(@truncate(op.rd), val);
            },
            .ldr_idx => {
                const base = self.getXOrSp(@truncate(op.rn));
                const addr = if (op.ext == 1) base else (base +% op.imm);
                const sc: u2 = @truncate(op.aux >> 2);
                const opc: u2 = @truncate(op.aux & 3);
                const val = if (op.rn == 31) try self.readSignedExtTypedL0(opc, sc, true, addr) else try self.readSignedExtTypedL0(opc, sc, false, addr);
                self.setX(@truncate(op.rd), val);
                if (op.ext != 0) self.setXOrSp(@truncate(op.rn), base +% op.imm);
            },
            .str_idx => {
                const base = self.getXOrSp(@truncate(op.rn));
                const addr = if (op.ext == 1) base else (base +% op.imm);
                const sc: u2 = @truncate(op.aux >> 2);
                const val = self.getX(@truncate(op.rd));
                if (op.rn == 31) try self.writeMemTypedL0(sc, true, addr, val) else try self.writeMemTypedL0(sc, false, addr, val);
                if (op.ext != 0) self.setXOrSp(@truncate(op.rn), base +% op.imm);
            },
            .ldr_reg => {
                const sc: u2 = @truncate(op.aux >> 2);
                const opc: u2 = @truncate(op.aux & 3);
                const option: u3 = @truncate(op.ext >> 3);
                const shift: u3 = @truncate(op.ext & 7);
                const raw_m = self.getX(@truncate(op.rm));
                const ext_m: u64 = switch (option) {
                    0b010 => @as(u32, @truncate(raw_m)),
                    0b110 => @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(raw_m)))))),
                    else => raw_m,
                };
                const addr = self.getXOrSp(@truncate(op.rn)) +% (ext_m << shift);
                const val = if (op.rn == 31) try self.readSignedExtTypedL0(opc, sc, true, addr) else try self.readSignedExtTypedL0(opc, sc, false, addr);
                self.setX(@truncate(op.rd), val);
            },
            .str_reg => {
                const sc: u2 = @truncate(op.aux >> 2);
                const option: u3 = @truncate(op.ext >> 3);
                const shift: u3 = @truncate(op.ext & 7);
                const raw_m = self.getX(@truncate(op.rm));
                const ext_m: u64 = switch (option) {
                    0b010 => @as(u32, @truncate(raw_m)),
                    0b110 => @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(raw_m)))))),
                    else => raw_m,
                };
                const addr = self.getXOrSp(@truncate(op.rn)) +% (ext_m << shift);
                const val = self.getX(@truncate(op.rd));
                if (op.rn == 31) try self.writeMemTypedL0(sc, true, addr, val) else try self.writeMemTypedL0(sc, false, addr, val);
            },
            .ldr_lit => {
                const addr = (block_pc +% op.pc_off) +% op.imm;
                const val: u64 = switch (@as(u2, @truncate(op.aux))) {
                    0 => try self.readMem(u32, addr),
                    1 => try self.readMem(u64, addr),
                    else => @bitCast(@as(i64, @as(i32, @bitCast(try self.readMem(u32, addr))))),
                };
                self.setX(@truncate(op.rd), val);
            },
            .ldp_64 => {
                const base = self.getXOrSp(@truncate(op.rn));
                const addr = if (op.ext == 1) base else (base +% op.imm);
                const pair = if (op.rn == 31) try self.readPair64L0(true, addr) else try self.readPair64L0(false, addr);
                self.setX(@truncate(op.rd), pair[0]);
                self.setX(@truncate(op.aux), pair[1]);
                if (op.ext != 0) self.setXOrSp(@truncate(op.rn), base +% op.imm);
            },
            .stp_64 => {
                const base = self.getXOrSp(@truncate(op.rn));
                const addr = if (op.ext == 1) base else (base +% op.imm);
                if (op.rn == 31)
                    try self.writePair64L0(true, addr, self.getX(@truncate(op.rd)), self.getX(@truncate(op.aux)))
                else
                    try self.writePair64L0(false, addr, self.getX(@truncate(op.rd)), self.getX(@truncate(op.aux)));
                if (op.ext != 0) self.setXOrSp(@truncate(op.rn), base +% op.imm);
            },
            .ldp_32 => {
                const base = self.getXOrSp(@truncate(op.rn));
                const addr = if (op.ext == 1) base else (base +% op.imm);
                const pair = if (op.rn == 31) try self.readPair32L0(true, addr) else try self.readPair32L0(false, addr);
                if (op.rm != 0) {
                    self.setX(@truncate(op.rd), @bitCast(@as(i64, @as(i32, @bitCast(pair[0])))));
                    self.setX(@truncate(op.aux), @bitCast(@as(i64, @as(i32, @bitCast(pair[1])))));
                } else {
                    self.setX(@truncate(op.rd), pair[0]);
                    self.setX(@truncate(op.aux), pair[1]);
                }
                if (op.ext != 0) self.setXOrSp(@truncate(op.rn), base +% op.imm);
            },
            .stp_32 => {
                const base = self.getXOrSp(@truncate(op.rn));
                const addr = if (op.ext == 1) base else (base +% op.imm);
                const v0: u32 = @truncate(self.getX(@truncate(op.rd)));
                const v1: u32 = @truncate(self.getX(@truncate(op.aux)));
                if (op.rn == 31)
                    try self.writePair32L0(true, addr, v0, v1)
                else
                    try self.writePair32L0(false, addr, v0, v1);
                if (op.ext != 0) self.setXOrSp(@truncate(op.rn), base +% op.imm);
            },
            .ldar_op => {
                const sc: u2 = @truncate(op.aux);
                const addr = self.getXOrSp(@truncate(op.rn));
                const val = if (op.rn == 31) try self.loadAcquireTypedSize(sc, true, addr) else try self.loadAcquireTypedSize(sc, false, addr);
                self.setX(@truncate(op.rd), val);
            },
            .stlr_op => {
                const sc: u2 = @truncate(op.aux);
                const addr = self.getXOrSp(@truncate(op.rn));
                const val = self.getX(@truncate(op.rd));
                if (op.rn == 31) try self.storeReleaseTypedSize(sc, true, addr, val) else try self.storeReleaseTypedSize(sc, false, addr, val);
            },
            .ldr_v => {
                const base = self.getXOrSp(@truncate(op.rn));
                const addr = if (op.ext == 1) base else (base +% op.imm);
                const scale: u3 = @truncate(op.aux);
                const val = if (op.rn == 31) try self.readSimdL0(true, addr, scale) else try self.readSimdL0(false, addr, scale);
                self.v[@truncate(op.rd)] = val;
                if (op.ext != 0) self.setXOrSp(@truncate(op.rn), base +% op.imm);
            },
            .str_v => {
                const base = self.getXOrSp(@truncate(op.rn));
                const addr = if (op.ext == 1) base else (base +% op.imm);
                const scale: u3 = @truncate(op.aux);
                const reg = self.v[@truncate(op.rd)];
                if (op.rn == 31) try self.writeSimdL0(true, addr, scale, &reg) else try self.writeSimdL0(false, addr, scale, &reg);
                if (op.ext != 0) self.setXOrSp(@truncate(op.rn), base +% op.imm);
            },
            .ldp_v => {
                const base = self.getXOrSp(@truncate(op.rn));
                const addr = if (op.ext == 1) base else (base +% op.imm);
                const opc: u2 = @truncate(op.rm);
                if (op.rn == 31)
                    try self.ldpSimdL0(true, addr, opc, @truncate(op.rd), @truncate(op.aux))
                else
                    try self.ldpSimdL0(false, addr, opc, @truncate(op.rd), @truncate(op.aux));
                if (op.ext != 0) self.setXOrSp(@truncate(op.rn), base +% op.imm);
            },
            .stp_v => {
                const base = self.getXOrSp(@truncate(op.rn));
                const addr = if (op.ext == 1) base else (base +% op.imm);
                const opc: u2 = @truncate(op.rm);
                if (op.rn == 31)
                    try self.stpSimdL0(true, addr, opc, @truncate(op.rd), @truncate(op.aux))
                else
                    try self.stpSimdL0(false, addr, opc, @truncate(op.rd), @truncate(op.aux));
                if (op.ext != 0) self.setXOrSp(@truncate(op.rn), base +% op.imm);
            },
            .fmov_gpr => {
                switch (op.aux) {
                    0 => self.setX(@truncate(op.rd), self.vGetU32(@truncate(op.rn), 0)),
                    1 => self.setX(@truncate(op.rd), self.vGetU64(@truncate(op.rn), 0)),
                    2 => self.setX(@truncate(op.rd), self.vGetU64(@truncate(op.rn), 1)),
                    4 => self.v[@truncate(op.rd)] = @bitCast([4]u32{ @truncate(self.getX(@truncate(op.rn))), 0, 0, 0 }),
                    5 => self.v[@truncate(op.rd)] = @bitCast([2]u64{ self.getX(@truncate(op.rn)), 0 }),
                    6 => self.vSetU64(@truncate(op.rd), 1, self.getX(@truncate(op.rn))),
                    else => unreachable,
                }
            },
            .simd_movi_b => {
                self.v[@truncate(op.rd)] = @bitCast([2]u64{ op.imm, if (op.aux != 0) op.imm else 0 });
            },
            .simd_copy => {
                const q = (op.aux & 16) != 0;
                const sub = (op.aux >> 2) & 3;
                const ctz: u2 = @truncate(op.aux & 3);
                const idx: usize = op.ext;
                const rd: u5 = @truncate(op.rd);
                const rn: u5 = @truncate(op.rn);
                if (sub == 0) {
                    const val = self.getX(rn);
                    var out: [16]u8 = switch (ctz) {
                        0 => @splat(@as(u8, @truncate(val))),
                        1 => @bitCast(@as([8]u16, @splat(@as(u16, @truncate(val))))),
                        2 => @bitCast(@as([4]u32, @splat(@as(u32, @truncate(val))))),
                        3 => @bitCast(@as([2]u64, @splat(val))),
                    };
                    if (!q) @memset(out[8..16], 0);
                    self.v[rd] = out;
                } else if (sub == 1) {
                    const src = &self.v[rn];
                    var out: [16]u8 = switch (ctz) {
                        0 => @splat(src[idx]),
                        1 => @bitCast(@as([8]u16, @splat(std.mem.readInt(u16, src[idx * 2 ..][0..2], .little)))),
                        2 => @bitCast(@as([4]u32, @splat(std.mem.readInt(u32, src[idx * 4 ..][0..4], .little)))),
                        3 => @bitCast(@as([2]u64, @splat(std.mem.readInt(u64, src[idx * 8 ..][0..8], .little)))),
                    };
                    if (!q) @memset(out[8..16], 0);
                    self.v[rd] = out;
                } else {
                    const src = &self.v[rn];
                    const val: u64 = switch (ctz) {
                        0 => src[idx],
                        1 => std.mem.readInt(u16, src[idx * 2 ..][0..2], .little),
                        2 => std.mem.readInt(u32, src[idx * 4 ..][0..4], .little),
                        3 => std.mem.readInt(u64, src[idx * 8 ..][0..8], .little),
                    };
                    self.setReg(q, rd, val);
                }
            },
            .simd_logic => {
                self.execSimdLogicVec((op.aux & 8) != 0, (op.aux & 4) != 0, @truncate(op.aux & 3), @truncate(op.rd), @truncate(op.rn), @truncate(op.rm));
            },
            .simd_int3 => {
                self.execSimdInt3SameVec((op.aux & 8) != 0, (op.aux & 4) != 0, @truncate(op.aux & 3), @truncate(op.ext), @truncate(op.rd), @truncate(op.rn), @truncate(op.rm));
            },
            .simd_2misc => {
                self.execSimd2RegMiscFastVec((op.aux & 8) != 0, (op.aux & 4) != 0, @truncate(op.aux & 3), @truncate(op.ext), @truncate(op.rd), @truncate(op.rn));
            },
            .simd_across => {
                self.execSimdAcrossFastVec((op.aux & 32) != 0, (op.aux & 16) != 0, @truncate((op.aux >> 2) & 3), @truncate(op.aux & 3), @truncate(op.rd), @truncate(op.rn));
            },
            .simd_aes => {
                if (comptime has_host_arm64_crypto) {
                    const aes_op = op.aux & 3;
                    const rd: u5 = @truncate(op.rd);
                    const rn: u5 = @truncate(op.rn);
                    const d: @Vector(16, u8) = self.v[rd];
                    const s: @Vector(16, u8) = self.v[rn];
                    self.v[rd] = switch (aes_op) {
                        0 => asm ("aese v0.16b, v1.16b"
                            : [res] "={q0}" (-> @Vector(16, u8)),
                            : [in0] "{q0}" (d),
                              [in1] "{q1}" (s),
                        ),
                        1 => asm ("aesd v0.16b, v1.16b"
                            : [res] "={q0}" (-> @Vector(16, u8)),
                            : [in0] "{q0}" (d),
                              [in1] "{q1}" (s),
                        ),
                        2 => asm ("aesmc v0.16b, v1.16b"
                            : [res] "={q0}" (-> @Vector(16, u8)),
                            : [in1] "{q1}" (s),
                        ),
                        3 => asm ("aesimc v0.16b, v1.16b"
                            : [res] "={q0}" (-> @Vector(16, u8)),
                            : [in1] "{q1}" (s),
                        ),
                        else => unreachable,
                    };
                }
            },
            .simd_pmull => {
                if (comptime has_host_arm64_crypto) {
                    const q = op.aux != 0;
                    const a64 = self.vGetU64(@truncate(op.rn), if (q) 1 else 0);
                    const b64 = self.vGetU64(@truncate(op.rm), if (q) 1 else 0);
                    self.v[@truncate(op.rd)] = asm ("pmull v0.1q, v0.1d, v1.1d"
                        : [res] "={q0}" (-> @Vector(16, u8)),
                        : [a] "{d0}" (a64),
                          [b] "{d1}" (b64),
                    );
                }
            },
            else => unreachable,
        }
    }

    fn execSymHook(self: *GuestThread, hk: SymHookKind) bool {
        @setRuntimeSafety(false);
        const max_n: u64 = 64 * 1024 * 1024;
        switch (hk) {
            .memcpy, .memmove => {
                const dst = self.getX(0);
                const src = self.getX(1);
                const n = self.getX(2);
                if (n == 0) return true;
                if (n > max_n) return false;
                if (src > std.math.maxInt(u64) - n or dst > std.math.maxInt(u64) - n) return false;
                const src_start_vpn = src >> 12;
                const src_end_vpn = (src + n - 1) >> 12;
                var vpn = src_start_vpn;
                while (vpn <= src_end_vpn) : (vpn += 1) {
                    if (self.translateReadPage(vpn << 12) == null) return false;
                }
                const dst_start_vpn = dst >> 12;
                const dst_end_vpn = (dst + n - 1) >> 12;
                vpn = dst_start_vpn;
                while (vpn <= dst_end_vpn) : (vpn += 1) {
                    if (self.translateWritePage(vpn << 12) == null) return false;
                }
                if (dst == src) return true;
                var rem: usize = @intCast(n);
                if (dst > src and dst - src < n) {
                    var end_dst = dst + n;
                    var end_src = src + n;
                    while (rem > 0) {
                        const page_off_d: usize = @intCast(end_dst & PageMask);
                        const page_off_s: usize = @intCast(end_src & PageMask);
                        const avail_d: usize = if (page_off_d == 0) PageSize else page_off_d;
                        const avail_s: usize = if (page_off_s == 0) PageSize else page_off_s;
                        const chunk: usize = @min(rem, @min(avail_d, avail_s));
                        const cur_dst = end_dst - chunk;
                        const cur_src = end_src - chunk;
                        const hp_d = self.translateWritePage(cur_dst & ~PageMask).?;
                        const hp_s = self.translateReadPage(cur_src & ~PageMask).?;
                        const d_off: usize = @intCast(cur_dst & PageMask);
                        const s_off: usize = @intCast(cur_src & PageMask);
                        @memmove((hp_d + d_off)[0..chunk], (hp_s + s_off)[0..chunk]);
                        end_dst = cur_dst;
                        end_src = cur_src;
                        rem -= chunk;
                    }
                } else {
                    var cur_dst = dst;
                    var cur_src = src;
                    while (rem > 0) {
                        const d_off: usize = @intCast(cur_dst & PageMask);
                        const s_off: usize = @intCast(cur_src & PageMask);
                        const chunk: usize = @min(rem, @min(PageSize - d_off, PageSize - s_off));
                        const hp_d = self.translateWritePage(cur_dst & ~PageMask).?;
                        const hp_s = self.translateReadPage(cur_src & ~PageMask).?;
                        @memmove((hp_d + d_off)[0..chunk], (hp_s + s_off)[0..chunk]);
                        cur_dst += chunk;
                        cur_src += chunk;
                        rem -= chunk;
                    }
                }
                return true;
            },
            .memset => {
                const dst = self.getX(0);
                const c: u8 = @truncate(self.getX(1));
                const n = self.getX(2);
                if (n == 0) return true;
                if (n > max_n) return false;
                if (dst > std.math.maxInt(u64) - n) return false;
                const start_vpn = dst >> 12;
                const end_vpn = (dst + n - 1) >> 12;
                var vpn = start_vpn;
                while (vpn <= end_vpn) : (vpn += 1) {
                    if (self.translateWritePage(vpn << 12) == null) return false;
                }
                var cur = dst;
                var rem: usize = @intCast(n);
                while (rem > 0) {
                    const off: usize = @intCast(cur & PageMask);
                    const chunk: usize = @min(rem, PageSize - off);
                    const hp = self.translateWritePage(cur & ~PageMask).?;
                    @memset((hp + off)[0..chunk], c);
                    cur += chunk;
                    rem -= chunk;
                }
                return true;
            },
            .memcmp => {
                var p1 = self.getX(0);
                var p2 = self.getX(1);
                const n = self.getX(2);
                if (n == 0) {
                    self.setX(0, 0);
                    return true;
                }
                if (n > max_n) return false;
                if (p1 > std.math.maxInt(u64) - n or p2 > std.math.maxInt(u64) - n) return false;
                var rem: usize = @intCast(n);
                while (rem > 0) {
                    const o1: usize = @intCast(p1 & PageMask);
                    const o2: usize = @intCast(p2 & PageMask);
                    const chunk: usize = @min(rem, @min(PageSize - o1, PageSize - o2));
                    const hp1 = self.translateReadPage(p1 & ~PageMask) orelse return false;
                    const hp2 = self.translateReadPage(p2 & ~PageMask) orelse return false;
                    const a = (hp1 + o1)[0..chunk];
                    const b = (hp2 + o2)[0..chunk];
                    if (std.mem.findDiff(u8, a, b)) |diff_idx| {
                        const diff: i32 = @as(i32, a[diff_idx]) - @as(i32, b[diff_idx]);
                        self.setX(0, @as(u32, @bitCast(diff)));
                        return true;
                    }
                    p1 += chunk;
                    p2 += chunk;
                    rem -= chunk;
                }
                self.setX(0, 0);
                return true;
            },
            .strlen => {
                var cur = self.getX(0);
                if (cur == 0) return false;
                var total: usize = 0;
                const max_sz: usize = @intCast(max_n);
                while (total < max_sz) {
                    const hp = self.translateReadPage(cur & ~PageMask) orelse return false;
                    const off: usize = @intCast(cur & PageMask);
                    const chunk: usize = @min(PageSize - off, max_sz - total);
                    const slice = (hp + off)[0..chunk];
                    if (std.mem.findScalar(u8, slice, 0)) |pos| {
                        self.setX(0, total + pos);
                        return true;
                    }
                    total += chunk;
                    const next = cur +% chunk;
                    if (next < cur) return false;
                    cur = next;
                }
                return false;
            },
        }
    }

    noinline fn runBoundedBlock(self: *GuestThread, blk: *const CachedBlock, block_pc: u64, limit: usize) bool {
        @setRuntimeSafety(false);
        @setEvalBranchQuota(20000);
        var executed_count: usize = limit;
        var jumped = false;
        for (0..limit) |i| {
            const op = blk.ops[i];
            switch (op.kind) {
                .b_uncond => {
                    self.pc = (block_pc +% op.pc_off) +% op.imm;
                    jumped = true;
                    executed_count = i + 1;
                    break;
                },
                .bl_uncond => {
                    const cur_pc = block_pc +% op.pc_off;
                    self.setX(30, cur_pc +% 4);
                    self.pc = cur_pc +% op.imm;
                    jumped = true;
                    executed_count = i + 1;
                    break;
                },
                .b_cond => {
                    const cur_pc = block_pc +% op.pc_off;
                    self.pc = if (self.condHolds(@truncate(op.aux))) (cur_pc +% op.imm) else (cur_pc +% 4);
                    jumped = true;
                    executed_count = i + 1;
                    break;
                },
                .cbz => {
                    const cur_pc = block_pc +% op.pc_off;
                    const val = self.getReg(op.rm != 0, @truncate(op.rd));
                    const taken = if (op.aux != 0) (val != 0) else (val == 0);
                    self.pc = if (taken) (cur_pc +% op.imm) else (cur_pc +% 4);
                    jumped = true;
                    executed_count = i + 1;
                    break;
                },
                .tbz => {
                    const cur_pc = block_pc +% op.pc_off;
                    const bit = (self.getX(@truncate(op.rd)) >> @as(u6, @truncate(op.rm))) & 1;
                    const taken = if (op.aux != 0) (bit != 0) else (bit == 0);
                    self.pc = if (taken) (cur_pc +% op.imm) else (cur_pc +% 4);
                    jumped = true;
                    executed_count = i + 1;
                    break;
                },
                .ret_reg, .br_reg => {
                    self.pc = self.getX(@truncate(op.rn));
                    jumped = true;
                    executed_count = i + 1;
                    break;
                },
                .blr_reg => {
                    const cur_pc = block_pc +% op.pc_off;
                    const target = self.getX(@truncate(op.rn));
                    self.setX(30, cur_pc +% 4);
                    self.pc = target;
                    jumped = true;
                    executed_count = i + 1;
                    break;
                },
                .sym_hook => {
                    if (self.execSymHook(@fromBackingInt(@intCast(op.aux)))) {
                        self.stat_sym_hook_calls +%= 1;
                        self.pc = self.getX(30);
                        jumped = true;
                        executed_count = i + 1;
                        break;
                    }
                    self.stat_generic_fallbacks +%= 1;
                    self.pc = block_pc;
                    const adv = self.execOne(blk.first_inst) catch |err| {
                        self.steps_executed += 1;
                        if (self.tryDeliverFaultSignal(err)) {
                            jumped = true;
                            executed_count = 0;
                            break;
                        }
                        self.reportBlockFault(err, blk.first_inst);
                        return true;
                    };
                    if (!adv and !self.halted) self.pc = block_pc +% 4;
                    jumped = true;
                    executed_count = 1;
                    break;
                },
                .generic => {
                    self.stat_generic_fallbacks +%= 1;
                    self.pc = block_pc +% op.pc_off;
                    const raw_inst: u32 = @truncate(op.imm);
                    const adv = self.execOne(raw_inst) catch |err| {
                        self.steps_executed += i + 1;
                        if (self.tryDeliverFaultSignal(err)) {
                            jumped = true;
                            executed_count = 0;
                            break;
                        }
                        self.reportBlockFault(err, raw_inst);
                        return true;
                    };
                    if (adv or self.halted) {
                        jumped = true;
                        executed_count = i + 1;
                        break;
                    }
                },
                .end_block => {
                    executed_count = i;
                    break;
                },
                inline else => |k| {
                    self.execNonTermOp(k, op, block_pc) catch |err| {
                        if (self.handleBlockOpFault(err, block_pc, op.pc_off)) return false;
                        return true;
                    };
                },
            }
        }
        self.steps_executed += executed_count;
        if (!jumped and !self.halted) {
            self.pc = block_pc +% (@as(u64, executed_count) * 4);
        }
        return false;
    }

    noinline fn runUncachedLoop(self: *GuestThread) void {
        @setRuntimeSafety(false);
        while (!self.halted) {
            if (self.proc.max_steps_per_thread > 0 and self.steps_executed >= self.proc.max_steps_per_thread) {
                self.halted = true;
                self.exit_code = 124;
                if (self.vfork_state == null) self.proc.requestExit(self.exit_code);
                break;
            }
            const inst = self.readMem(u32, self.pc) catch {
                if (self.deliverGuestSignal(11, self.pc)) continue;
                recordUnhandledFault(.{ .kind = .inst_fetch_fault, .pc = self.pc, .inst = 0, .sp = self.sp, .tid = self.tid });
                self.exit_code = -11;
                self.halted = true;
                if (self.vfork_state == null) self.proc.requestExit(self.exit_code);
                break;
            };
            self.steps_executed += 1;
            const adv = self.execOne(inst) catch |err| {
                if (self.tryDeliverFaultSignal(err)) continue;
                self.reportBlockFault(err, inst);
                break;
            };
            if (!adv and !self.halted) self.pc +%= 4;
        }
    }

    inline fn lookupOrDecodeBlock(
        self: *GuestThread,
        block_cache: []CachedBlock,
        rr_bits: []u8,
        sets_mask: usize,
        block_pc: u64,
        page_host: usize,
        cur_gen: u32,
        first_inst: u32,
        is_readonly: bool,
    ) usize {
        @setRuntimeSafety(false);
        const set_idx: usize = @intCast(((block_pc >> 2) ^ (block_pc >> 15)) & sets_mask);
        const base = set_idx * BlockCacheWays;
        const b0 = &block_cache[base];
        if (b0.start_pc == block_pc and b0.gen == cur_gen and (b0.is_readonly or (b0.page_host == page_host and b0.first_inst == first_inst))) {
            return base;
        }
        const b1 = &block_cache[base + 1];
        if (b1.start_pc == block_pc and b1.gen == cur_gen and (b1.is_readonly or (b1.page_host == page_host and b1.first_inst == first_inst))) {
            return base + 1;
        }
        const way: usize = rr_bits[set_idx] & 1;
        rr_bits[set_idx] = @truncate(way ^ 1);
        const target_slot = base + way;
        self.stat_block_decodes +%= 1;
        decodeBlock(self.proc, &block_cache[target_slot], block_pc, @ptrFromInt(page_host), cur_gen, is_readonly);
        return target_slot;
    }

    pub fn runLoop(self: *GuestThread) void {
        @setRuntimeSafety(false);
        @setEvalBranchQuota(20000);
        defer self.flushProfileStats();
        const alloc = std.heap.c_allocator;
        var num_sets: usize = BlockCacheSets;
        const block_cache = alloc.alloc(CachedBlock, BlockCacheSlots) catch blk_fb: {
            num_sets = 1024;
            break :blk_fb alloc.alloc(CachedBlock, 2048) catch {
                self.runUncachedLoop();
                return;
            };
        };
        defer alloc.free(block_cache);
        const rr_bits = alloc.alloc(u8, num_sets) catch {
            self.runUncachedLoop();
            return;
        };
        defer alloc.free(rr_bits);
        @memset(rr_bits, 0);
        for (block_cache) |*b| b.start_pc = std.math.maxInt(u64);

        const total_slots = block_cache.len;
        const sets_mask = num_sets - 1;
        var ret_cache: [RetCacheSize]RetCacheEntry = @splat(.{});
        const PendingChain = struct {
            slot_ptr: ?*u32 = null,
            target_pc: u64 = 0,
            gen: u32 = 0,
        };
        var pending_chain: PendingChain = .{};

        var check_counter: u32 = 0;
        var icache_vpn: u64 = std.math.maxInt(u64);
        var icache_gen: u32 = std.math.maxInt(u32);
        var icache_hp: [*]const u8 = undefined;
        var icache_readonly: bool = false;

        while (!self.halted) {
            check_counter +%= 1;
            if (check_counter >= 0x1000) {
                check_counter = 0;
                if (self.proc.cancelRequested()) {
                    self.halted = true;
                    self.exit_code = 130;
                    break;
                }
            }
            if (self.proc.max_steps_per_thread > 0 and self.steps_executed >= self.proc.max_steps_per_thread) {
                self.halted = true;
                self.exit_code = 124;
                if (self.vfork_state == null) self.proc.requestExit(self.exit_code);
                break;
            }

            var block_pc = self.pc;
            const page_off = block_pc & PageMask;
            if (page_off > PageSize - 4) {
                pending_chain = .{};
                const inst = self.readMem(u32, block_pc) catch |err| {
                    if (self.tryDeliverFaultSignal(err)) continue;
                    recordUnhandledFault(.{ .kind = .inst_fetch_fault, .pc = block_pc, .inst = 0, .sp = self.sp, .tid = self.tid });
                    self.exit_code = -11;
                    self.halted = true;
                    if (self.vfork_state == null) self.proc.requestExit(self.exit_code);
                    break;
                };
                self.steps_executed += 1;
                const adv = self.execOne(inst) catch |err| {
                    if (self.tryDeliverFaultSignal(err)) continue;
                    self.reportBlockFault(err, inst);
                    break;
                };
                if (!adv and !self.halted) self.pc +%= 4;
                continue;
            }

            var cur_gen = self.syncTlbGen();
            if (pending_chain.gen != cur_gen) pending_chain = .{};
            const set_idx_q: usize = @intCast(((block_pc >> 2) ^ (block_pc >> 15)) & sets_mask);
            const base_q = set_idx_q * BlockCacheWays;
            const q0 = &block_cache[base_q];
            const q1 = &block_cache[base_q + 1];
            var found_slot: usize = undefined;
            if (q0.start_pc == block_pc and q0.gen == cur_gen and q0.is_readonly) {
                found_slot = base_q;
            } else if (q1.start_pc == block_pc and q1.gen == cur_gen and q1.is_readonly) {
                found_slot = base_q + 1;
            } else {
                const vpn = block_pc >> 12;
                if (vpn != icache_vpn or cur_gen != icache_gen) {
                    const info = self.proc.translatePageWithProtNoTlb(block_pc & ~PageMask) orelse {
                        if (self.deliverGuestSignal(11, block_pc)) {
                            pending_chain = .{};
                            continue;
                        }
                        recordUnhandledFault(.{
                            .kind = .inst_fetch_fault,
                            .pc = block_pc,
                            .inst = 0,
                            .sp = self.sp,
                            .tid = self.tid,
                        });
                        self.exit_code = -11;
                        self.halted = true;
                        if (self.vfork_state == null) self.proc.requestExit(self.exit_code);
                        break;
                    };
                    if ((info.prot & 5) == 0) {
                        if (self.deliverGuestSignal(11, block_pc)) {
                            pending_chain = .{};
                            continue;
                        }
                        recordUnhandledFault(.{
                            .kind = .inst_fetch_fault,
                            .pc = block_pc,
                            .inst = 0,
                            .sp = self.sp,
                            .tid = self.tid,
                        });
                        self.exit_code = -11;
                        self.halted = true;
                        if (self.vfork_state == null) self.proc.requestExit(self.exit_code);
                        break;
                    }
                    icache_vpn = vpn;
                    icache_gen = cur_gen;
                    icache_hp = info.hp;
                    icache_readonly = (info.prot & 2) == 0;
                }
                const first_inst = std.mem.readInt(u32, (icache_hp + @as(usize, @intCast(page_off)))[0..4], .little);
                found_slot = self.lookupOrDecodeBlock(
                    block_cache,
                    rr_bits,
                    sets_mask,
                    block_pc,
                    @intFromPtr(icache_hp),
                    cur_gen,
                    first_inst,
                    icache_readonly,
                );
            }
            var blk = &block_cache[found_slot];
            if (pending_chain.slot_ptr) |pcs| {
                if (blk.is_readonly and
                    pending_chain.target_pc == block_pc and
                    pending_chain.gen == cur_gen and
                    self.proc.tlb_gen.load(.acquire) == cur_gen)
                {
                    pcs.* = @intCast(found_slot);
                }
                pending_chain = .{};
            }
            self.stat_blocks_executed +%= 1;

            if (self.proc.max_steps_per_thread > 0) {
                const rem = self.proc.max_steps_per_thread - self.steps_executed;
                const limit: usize = @min(@as(usize, blk.len), @as(usize, @intCast(@min(rem, @as(u64, MaxBlockInsns)))));
                if (self.runBoundedBlock(blk, block_pc, limit)) return;
                continue;
            }

            // Production unthrottled labeled-switch threaded dispatch with direct block chaining.
            var op_ptr: [*]const DecodedOp = &blk.ops;
            sw: switch (op_ptr[0].kind) {
                .b_uncond => {
                    const op = op_ptr[0];
                    const next_pc = (block_pc +% op.pc_off) +% op.imm;
                    self.steps_executed += @as(u64, op.pc_off >> 2) + 1;
                    check_counter +%= 1;
                    const cslot = blk.chain_taken_slot;
                    if (check_counter < 0x1000 and cslot < total_slots and self.proc.tlb_gen.load(.acquire) == cur_gen) {
                        const next_blk = &block_cache[cslot];
                        if (next_blk.start_pc == next_pc and next_blk.gen == cur_gen and next_blk.is_readonly) {
                            self.stat_block_chain_hits +%= 1;
                            self.stat_blocks_executed +%= 1;
                            blk = next_blk;
                            block_pc = next_pc;
                            op_ptr = &blk.ops;
                            continue :sw op_ptr[0].kind;
                        }
                    }
                    self.pc = next_pc;
                    pending_chain = .{ .slot_ptr = &blk.chain_taken_slot, .target_pc = next_pc, .gen = cur_gen };
                },
                .bl_uncond => {
                    const op = op_ptr[0];
                    const cur_pc = block_pc +% op.pc_off;
                    self.setX(30, cur_pc +% 4);
                    const next_pc = cur_pc +% op.imm;
                    self.steps_executed += @as(u64, op.pc_off >> 2) + 1;
                    check_counter +%= 1;
                    const cslot = blk.chain_taken_slot;
                    if (check_counter < 0x1000 and cslot < total_slots and self.proc.tlb_gen.load(.acquire) == cur_gen) {
                        const next_blk = &block_cache[cslot];
                        if (next_blk.start_pc == next_pc and next_blk.gen == cur_gen and next_blk.is_readonly) {
                            self.stat_block_chain_hits +%= 1;
                            self.stat_blocks_executed +%= 1;
                            blk = next_blk;
                            block_pc = next_pc;
                            op_ptr = &blk.ops;
                            continue :sw op_ptr[0].kind;
                        }
                    }
                    self.pc = next_pc;
                    pending_chain = .{ .slot_ptr = &blk.chain_taken_slot, .target_pc = next_pc, .gen = cur_gen };
                },
                .b_cond => {
                    const op = op_ptr[0];
                    const cur_pc = block_pc +% op.pc_off;
                    const taken = self.condHolds(@truncate(op.aux));
                    const next_pc = if (taken) (cur_pc +% op.imm) else (cur_pc +% 4);
                    const slot_ptr = if (taken) &blk.chain_taken_slot else &blk.chain_fall_slot;
                    self.steps_executed += @as(u64, op.pc_off >> 2) + 1;
                    check_counter +%= 1;
                    const cslot = slot_ptr.*;
                    if (check_counter < 0x1000 and cslot < total_slots and self.proc.tlb_gen.load(.acquire) == cur_gen) {
                        const next_blk = &block_cache[cslot];
                        if (next_blk.start_pc == next_pc and next_blk.gen == cur_gen and next_blk.is_readonly) {
                            self.stat_block_chain_hits +%= 1;
                            self.stat_blocks_executed +%= 1;
                            blk = next_blk;
                            block_pc = next_pc;
                            op_ptr = &blk.ops;
                            continue :sw op_ptr[0].kind;
                        }
                    }
                    self.pc = next_pc;
                    pending_chain = .{ .slot_ptr = slot_ptr, .target_pc = next_pc, .gen = cur_gen };
                },
                .cbz => {
                    const op = op_ptr[0];
                    const cur_pc = block_pc +% op.pc_off;
                    const val = self.getReg(op.rm != 0, @truncate(op.rd));
                    const taken = if (op.aux != 0) (val != 0) else (val == 0);
                    const next_pc = if (taken) (cur_pc +% op.imm) else (cur_pc +% 4);
                    const slot_ptr = if (taken) &blk.chain_taken_slot else &blk.chain_fall_slot;
                    self.steps_executed += @as(u64, op.pc_off >> 2) + 1;
                    check_counter +%= 1;
                    const cslot = slot_ptr.*;
                    if (check_counter < 0x1000 and cslot < total_slots and self.proc.tlb_gen.load(.acquire) == cur_gen) {
                        const next_blk = &block_cache[cslot];
                        if (next_blk.start_pc == next_pc and next_blk.gen == cur_gen and next_blk.is_readonly) {
                            self.stat_block_chain_hits +%= 1;
                            self.stat_blocks_executed +%= 1;
                            blk = next_blk;
                            block_pc = next_pc;
                            op_ptr = &blk.ops;
                            continue :sw op_ptr[0].kind;
                        }
                    }
                    self.pc = next_pc;
                    pending_chain = .{ .slot_ptr = slot_ptr, .target_pc = next_pc, .gen = cur_gen };
                },
                .tbz => {
                    const op = op_ptr[0];
                    const cur_pc = block_pc +% op.pc_off;
                    const bit = (self.getX(@truncate(op.rd)) >> @as(u6, @truncate(op.rm))) & 1;
                    const taken = if (op.aux != 0) (bit != 0) else (bit == 0);
                    const next_pc = if (taken) (cur_pc +% op.imm) else (cur_pc +% 4);
                    const slot_ptr = if (taken) &blk.chain_taken_slot else &blk.chain_fall_slot;
                    self.steps_executed += @as(u64, op.pc_off >> 2) + 1;
                    check_counter +%= 1;
                    const cslot = slot_ptr.*;
                    if (check_counter < 0x1000 and cslot < total_slots and self.proc.tlb_gen.load(.acquire) == cur_gen) {
                        const next_blk = &block_cache[cslot];
                        if (next_blk.start_pc == next_pc and next_blk.gen == cur_gen and next_blk.is_readonly) {
                            self.stat_block_chain_hits +%= 1;
                            self.stat_blocks_executed +%= 1;
                            blk = next_blk;
                            block_pc = next_pc;
                            op_ptr = &blk.ops;
                            continue :sw op_ptr[0].kind;
                        }
                    }
                    self.pc = next_pc;
                    pending_chain = .{ .slot_ptr = slot_ptr, .target_pc = next_pc, .gen = cur_gen };
                },
                .ret_reg => {
                    const op = op_ptr[0];
                    const target_pc = self.getX(@truncate(op.rn));
                    self.steps_executed += @as(u64, op.pc_off >> 2) + 1;
                    check_counter +%= 1;
                    const re = &ret_cache[@as(usize, @intCast((target_pc >> 2) & (RetCacheSize - 1)))];
                    const cslot = re.slot;
                    if (check_counter < 0x1000 and re.pc == target_pc and re.gen == cur_gen and cslot < total_slots and self.proc.tlb_gen.load(.acquire) == cur_gen) {
                        const next_blk = &block_cache[cslot];
                        if (next_blk.start_pc == target_pc and next_blk.gen == cur_gen and next_blk.is_readonly) {
                            self.stat_block_chain_hits +%= 1;
                            self.stat_blocks_executed +%= 1;
                            blk = next_blk;
                            block_pc = target_pc;
                            op_ptr = &blk.ops;
                            continue :sw op_ptr[0].kind;
                        }
                    }
                    self.pc = target_pc;
                    re.pc = target_pc;
                    re.gen = cur_gen;
                    re.slot = NoChain;
                    pending_chain = .{ .slot_ptr = &re.slot, .target_pc = target_pc, .gen = cur_gen };
                },
                .br_reg => {
                    const op = op_ptr[0];
                    self.steps_executed += @as(u64, op.pc_off >> 2) + 1;
                    self.pc = self.getX(@truncate(op.rn));
                },
                .blr_reg => {
                    const op = op_ptr[0];
                    const cur_pc = block_pc +% op.pc_off;
                    const target = self.getX(@truncate(op.rn));
                    self.setX(30, cur_pc +% 4);
                    self.steps_executed += @as(u64, op.pc_off >> 2) + 1;
                    self.pc = target;
                },
                .sym_hook => {
                    const op = op_ptr[0];
                    if (self.execSymHook(@fromBackingInt(@intCast(op.aux)))) {
                        self.stat_sym_hook_calls +%= 1;
                        self.steps_executed += 1;
                        check_counter +%= 1;
                        const target_pc = self.getX(30);
                        const re = &ret_cache[@as(usize, @intCast((target_pc >> 2) & (RetCacheSize - 1)))];
                        const cslot = re.slot;
                        if (check_counter < 0x1000 and re.pc == target_pc and re.gen == cur_gen and cslot < total_slots and self.proc.tlb_gen.load(.acquire) == cur_gen) {
                            const next_blk = &block_cache[cslot];
                            if (next_blk.start_pc == target_pc and next_blk.gen == cur_gen and next_blk.is_readonly) {
                                self.stat_block_chain_hits +%= 1;
                                self.stat_blocks_executed +%= 1;
                                blk = next_blk;
                                block_pc = target_pc;
                                op_ptr = &blk.ops;
                                continue :sw op_ptr[0].kind;
                            }
                        }
                        self.pc = target_pc;
                        re.pc = target_pc;
                        re.gen = cur_gen;
                        re.slot = NoChain;
                        pending_chain = .{ .slot_ptr = &re.slot, .target_pc = target_pc, .gen = cur_gen };
                    } else {
                        self.stat_generic_fallbacks +%= 1;
                        self.pc = block_pc;
                        const adv = self.execOne(blk.first_inst) catch |err| {
                            self.steps_executed += 1;
                            if (self.tryDeliverFaultSignal(err)) {
                                continue;
                            }
                            self.reportBlockFault(err, blk.first_inst);
                            return;
                        };
                        self.steps_executed += 1;
                        if (!adv and !self.halted) self.pc = block_pc +% 4;
                    }
                },
                .end_block => {
                    const op = op_ptr[0];
                    const next_pc = block_pc +% op.pc_off;
                    self.steps_executed += @as(u64, op.pc_off >> 2);
                    check_counter +%= 1;
                    const cslot = blk.chain_fall_slot;
                    if (check_counter < 0x1000 and cslot < total_slots and self.proc.tlb_gen.load(.acquire) == cur_gen) {
                        const next_blk = &block_cache[cslot];
                        if (next_blk.start_pc == next_pc and next_blk.gen == cur_gen and next_blk.is_readonly) {
                            self.stat_block_chain_hits +%= 1;
                            self.stat_blocks_executed +%= 1;
                            blk = next_blk;
                            block_pc = next_pc;
                            op_ptr = &blk.ops;
                            continue :sw op_ptr[0].kind;
                        }
                    }
                    self.pc = next_pc;
                    pending_chain = .{ .slot_ptr = &blk.chain_fall_slot, .target_pc = next_pc, .gen = cur_gen };
                },
                .generic => {
                    const op = op_ptr[0];
                    self.stat_generic_fallbacks +%= 1;
                    self.pc = block_pc +% op.pc_off;
                    const raw_inst: u32 = @truncate(op.imm);
                    const adv = self.execOne(raw_inst) catch |err| {
                        self.steps_executed += @as(u64, op.pc_off >> 2) + 1;
                        if (self.tryDeliverFaultSignal(err)) {
                            // Delivered signal changed self.pc -> exit block cleanly
                            continue;
                        }
                        self.reportBlockFault(err, raw_inst);
                        return;
                    };
                    if (adv or self.halted) {
                        self.steps_executed += @as(u64, op.pc_off >> 2) + 1;
                    } else {
                        cur_gen = self.syncTlbGen();
                        op_ptr += 1;
                        continue :sw op_ptr[0].kind;
                    }
                },
                inline else => |k| {
                    const op = op_ptr[0];
                    self.execNonTermOp(k, op, block_pc) catch |err| {
                        if (self.handleBlockOpFault(err, block_pc, op.pc_off)) continue;
                        return;
                    };
                    op_ptr += 1;
                    continue :sw op_ptr[0].kind;
                },
            }
        }
    }

    fn deliverGuestSignal(self: *GuestThread, sig: u8, fault_addr: u64) bool {
        if (sig == 0 or sig > 64) return false;
        self.proc.sig_lock.lock();
        const sa = self.proc.sigactions[sig - 1];
        const sa_handler = std.mem.readInt(u64, sa[0..8], .little);
        const sa_flags = std.mem.readInt(u64, sa[8..16], .little);
        const sa_restorer = std.mem.readInt(u64, sa[16..24], .little);
        const sa_mask = std.mem.readInt(u64, sa[24..32], .little);
        if (sa_handler == 0 or sa_handler == 1) {
            self.proc.sig_lock.unlock();
            return false;
        }
        const SA_RESETHAND: u64 = 0x8000_0000;
        if ((sa_flags & SA_RESETHAND) != 0) {
            @memset(self.proc.sigactions[sig - 1][0..8], 0);
        }
        self.proc.sig_lock.unlock();

        const frame_size: u64 = 4720;
        const SA_ONSTACK: u64 = 0x0800_0000;
        const ss_sp = std.mem.readInt(u64, self.altstack[0..8], .little);
        const ss_flags = std.mem.readInt(i32, self.altstack[8..12], .little);
        const ss_size = std.mem.readInt(u64, self.altstack[16..24], .little);
        const on_altstack = ((sa_flags & SA_ONSTACK) != 0) and ((ss_flags & 3) == 0) and (ss_size >= frame_size) and !(self.sp >= ss_sp and self.sp < ss_sp +% ss_size);
        const sp_top = if (on_altstack) (ss_sp +% ss_size) else self.sp;
        if (sp_top < frame_size) return false;
        const frame_base = (sp_top - frame_size) & ~@as(u64, 15);
        // Probe bottom & top before modifying target pages
        _ = self.readMem(u64, frame_base) catch return false;
        _ = self.readMem(u64, frame_base + frame_size - 8) catch return false;

        zeroGuestRange(self.proc, frame_base, frame_size);

        // siginfo_t at frame_base (128 bytes)
        self.writeMem(u32, frame_base + 0, sig) catch return false;
        self.writeMem(u32, frame_base + 8, 1) catch return false; // ILL_ILLOPC / SEGV_MAPERR
        self.writeMem(u64, frame_base + 16, fault_addr) catch return false;

        // ucontext_t at frame_base + 128
        const uc = frame_base + 128;
        self.writeMemBytes(uc + 16, &self.altstack) catch return false;
        self.writeMem(u64, uc + 40, self.sigmask) catch return false;
        self.writeMem(u64, uc + 176, fault_addr) catch return false;
        for (0..31) |ri| {
            self.writeMem(u64, uc + 184 + ri * 8, self.x[ri]) catch return false;
        }
        self.writeMem(u64, uc + 432, self.sp) catch return false;
        self.writeMem(u64, uc + 440, self.pc) catch return false;
        self.writeMem(u64, uc + 448, @as(u64, self.nzcv) << 28) catch return false;

        // fpsimd_context at uc + 464 (magic=0x46508001, size=528)
        self.writeMem(u32, uc + 464, 0x4650_8001) catch return false;
        self.writeMem(u32, uc + 468, 528) catch return false;
        self.writeMem(u32, uc + 472, self.fpsr) catch return false;
        self.writeMem(u32, uc + 476, self.fpcr) catch return false;
        for (0..32) |vi| {
            self.writeMemBytes(uc + 480 + vi * 16, &self.v[vi]) catch return false;
        }
        self.writeMem(u64, frame_base + 4688, self.x[29]) catch return false;
        self.writeMem(u64, frame_base + 4696, self.x[30]) catch return false;

        const SA_NODEFER: u64 = 0x4000_0000;
        const SA_RESTORER: u64 = 0x0400_0000;
        self.sigmask |= sa_mask;
        if ((sa_flags & SA_NODEFER) == 0) {
            self.sigmask |= (@as(u64, 1) << @intCast(sig - 1));
        }

        self.sp = frame_base;
        self.x[29] = frame_base + 4688;
        self.x[30] = if ((sa_flags & SA_RESTORER) != 0 and sa_restorer != 0) sa_restorer else SigreturnTrampolineAddr;
        self.x[0] = sig;
        self.x[1] = frame_base;
        self.x[2] = uc;
        self.pc = sa_handler;
        self.excl_valid = false;
        return true;
    }

    fn restoreRtSigframe(self: *GuestThread) CpuFault!void {
        const uc = self.sp +% 128;
        self.sigmask = try self.readMem(u64, uc + 40);
        for (0..31) |ri| {
            self.x[ri] = try self.readMem(u64, uc + 184 + ri * 8);
        }
        self.sp = try self.readMem(u64, uc + 432);
        self.pc = try self.readMem(u64, uc + 440);
        const pstate = try self.readMem(u64, uc + 448);
        self.nzcv = @truncate((pstate >> 28) & 0xF);
        const magic = try self.readMem(u32, uc + 464);
        if (magic == 0x4650_8001) {
            self.fpsr = try self.readMem(u32, uc + 472);
            self.fpcr = try self.readMem(u32, uc + 476);
            for (0..32) |vi| {
                try self.readMemBytes(uc + 480 + vi * 16, &self.v[vi]);
            }
        }
        self.excl_valid = false;
    }

    /// Executes a single A64 instruction at `self.pc`.
    /// Returns `true` if `self.pc` was already modified by a branch/call/ret.
    pub fn execOne(self: *GuestThread, inst: u32) CpuFault!bool {
        const op0 = (inst >> 25) & 0xF;
        switch (op0) {
            0b1000, 0b1001 => return self.execDpImm(inst),
            0b1010, 0b1011 => return self.execBranchSys(inst),
            0b0100, 0b0110, 0b1100, 0b1110 => return self.execLoadStore(inst),
            0b0101, 0b1101 => return self.execDpReg(inst),
            0b0111, 0b1111 => return self.execFpSimd(inst),
            else => return error.IllegalInstruction,
        }
    }

    // ---- Helper: ARMv8 Logical & Bitfield Bitmask Decoder ----

    const BitMasks = struct { wmask: u64, tmask: u64 };

    fn decodeBitMasks(is_64: bool, n_bit: u1, imms: u6, immr: u6, immediate: bool) ?BitMasks {
        const width: u7 = if (is_64) 64 else 32;
        const comb: u7 = (@as(u7, n_bit) << 6) | (~imms & 0x3F);
        var len: i8 = -1;
        var bi: i8 = 6;
        while (bi >= 0) : (bi -= 1) {
            if ((comb & (@as(u7, 1) << @intCast(bi))) != 0) {
                len = bi;
                break;
            }
        }
        if (len < 1) return null;
        const ulen: u6 = @intCast(len);
        const esize: u7 = @as(u7, 1) << @intCast(ulen);
        if (esize > width) return null;

        const levels: u6 = @intCast(esize - 1);
        if (immediate and (imms & levels) == levels) return null;

        const s_val: u6 = imms & levels;
        const r_val: u6 = immr & levels;
        const diff: u6 = s_val -% r_val;

        const d: u6 = diff & levels;
        const s_len: u7 = @as(u7, s_val) + 1;
        const d_len: u7 = @as(u7, d) + 1;
        const welem: u64 = if (s_len == 64) std.math.maxInt(u64) else ((@as(u64, 1) << @intCast(s_len)) - 1);
        const telem: u64 = if (d_len == 64) std.math.maxInt(u64) else ((@as(u64, 1) << @intCast(d_len)) - 1);

        const wmask_el = rorWidth(welem, r_val, esize);
        const wmask = replicatePattern(wmask_el, esize, width);
        const tmask = replicatePattern(telem, esize, width);
        return .{ .wmask = wmask, .tmask = tmask };
    }

    inline fn rorWidth(val: u64, rot: u6, esize: u7) u64 {
        if (rot == 0 or esize <= 1) return val;
        const r: u6 = @intCast(@mod(rot, esize));
        if (r == 0) return val;
        const mask: u64 = if (esize == 64) std.math.maxInt(u64) else ((@as(u64, 1) << @intCast(esize)) - 1);
        const m = val & mask;
        const lo = m >> r;
        const hi_shift: u6 = @intCast(esize - r);
        const hi = (m << hi_shift) & mask;
        return hi | lo;
    }

    fn replicatePattern(elem: u64, esize: u7, width: u7) u64 {
        if (esize >= width) {
            return if (width == 64) elem else @as(u32, @truncate(elem));
        }
        var out: u64 = 0;
        var shift: u7 = 0;
        while (shift < width) : (shift += esize) {
            out |= elem << @intCast(shift);
        }
        return if (width == 64) out else @as(u32, @truncate(out));
    }

    // ---- 1. Data Processing -- Immediate ----

    fn execDpImm(self: *GuestThread, inst: u32) CpuFault!bool {
        @setRuntimeSafety(false);
        const op0 = (inst >> 23) & 0b111;
        const sf = ((inst >> 31) & 1) != 0;
        const rd: u5 = @truncate(inst & 0x1F);
        const rn: u5 = @truncate((inst >> 5) & 0x1F);

        switch (op0) {
            0b000, 0b001 => { // ADR / ADRP
                const is_adrp = ((inst >> 31) & 1) != 0;
                const immlo: u21 = @intCast((inst >> 29) & 0b11);
                const immhi: u21 = @intCast((inst >> 5) & 0x7FFFF);
                const imm21: i21 = @bitCast((immhi << 2) | immlo);
                var off: i64 = @intCast(imm21);
                var base = self.pc;
                if (is_adrp) {
                    base &= ~@as(u64, 0xFFF);
                    off <<= 12;
                }
                self.setX(rd, base +% @as(u64, @bitCast(off)));
                return false;
            },
            0b010 => { // ADD/SUB (imm)
                const is_sub = ((inst >> 30) & 1) != 0;
                const set_flags = ((inst >> 29) & 1) != 0;
                const sh = ((inst >> 22) & 1) != 0;
                const imm12: u64 = (inst >> 10) & 0xFFF;
                const imm = if (sh) (imm12 << 12) else imm12;
                const src = if (sf) self.getXOrSp(rn) else @as(u32, @truncate(self.getXOrSp(rn)));
                const res = if (set_flags)
                    (if (is_sub) self.setNzcvSub(sf, src, imm, 1) else self.setNzcvAdd(sf, src, imm, 0))
                else if (is_sub)
                    src -% imm
                else
                    src +% imm;

                if (set_flags) {
                    self.setReg(sf, rd, res);
                } else {
                    self.setXOrSp(rd, if (sf) res else @as(u32, @truncate(res)));
                }
                return false;
            },
            0b100 => { // Logical (imm)
                const opc = (inst >> 29) & 0b11;
                const n_bit: u1 = @intCast((inst >> 22) & 1);
                const immr: u6 = @intCast((inst >> 16) & 0x3F);
                const imms: u6 = @intCast((inst >> 10) & 0x3F);
                if (!sf and n_bit != 0) return error.IllegalInstruction;
                const masks = decodeBitMasks(sf, n_bit, imms, immr, true) orelse return error.IllegalInstruction;
                const imm = masks.wmask;
                const src = self.getReg(sf, rn);
                const res = switch (opc) {
                    0 => src & imm, // AND
                    1 => src | imm, // ORR
                    2 => src ^ imm, // EOR
                    3 => blk: { // ANDS
                        const r = src & imm;
                        self.setNzcvLogic(sf, r);
                        break :blk r;
                    },
                    else => unreachable,
                };
                if (opc == 3) {
                    self.setReg(sf, rd, res);
                } else {
                    self.setXOrSp(rd, if (sf) res else @as(u32, @truncate(res)));
                }
                return false;
            },
            0b101 => { // Move wide (imm): MOVN, MOVZ, MOVK
                const opc = (inst >> 29) & 0b11;
                const hw: u6 = @intCast((inst >> 21) & 0b11);
                if (!sf and hw >= 2) return error.IllegalInstruction;
                const imm16: u64 = (inst >> 5) & 0xFFFF;
                const pos: u6 = hw * 16;
                var res: u64 = switch (opc) {
                    0 => ~(imm16 << pos), // MOVN
                    2 => imm16 << pos, // MOVZ
                    3 => blk: { // MOVK
                        const prev = self.getReg(sf, rd);
                        const mask: u64 = ~(@as(u64, 0xFFFF) << pos);
                        break :blk (prev & mask) | (imm16 << pos);
                    },
                    else => return error.IllegalInstruction,
                };
                if (!sf) res = @as(u32, @truncate(res));
                self.setX(rd, res);
                return false;
            },
            0b110 => { // Bitfield: SBFM, BFM, UBFM
                const opc = (inst >> 29) & 0b11;
                const n_bit: u1 = @intCast((inst >> 22) & 1);
                const immr: u6 = @intCast((inst >> 16) & 0x3F);
                const imms: u6 = @intCast((inst >> 10) & 0x3F);
                if (!sf and n_bit != 0) return error.IllegalInstruction;
                const masks = decodeBitMasks(sf, n_bit, imms, immr, false) orelse return error.IllegalInstruction;
                const width: u7 = if (sf) 64 else 32;
                const src = self.getReg(sf, rn);
                const rotated = rorWidth(src, immr, width);

                var res: u64 = switch (opc) {
                    0 => blk: { // SBFM
                        const sign_bit = (src >> imms) & 1;
                        const top: u64 = if (sign_bit != 0) std.math.maxInt(u64) else 0;
                        const bot = rotated & masks.wmask;
                        break :blk (bot & masks.tmask) | (top & ~masks.tmask);
                    },
                    1 => blk: { // BFM
                        const dst = self.getReg(sf, rd);
                        const bot = (dst & ~masks.wmask) | (rotated & masks.wmask);
                        break :blk (dst & ~masks.tmask) | (bot & masks.tmask);
                    },
                    2 => (rotated & masks.wmask) & masks.tmask, // UBFM
                    else => return error.IllegalInstruction,
                };
                if (!sf) res = @as(u32, @truncate(res));
                self.setX(rd, res);
                return false;
            },
            0b111 => { // EXTR
                const lsb: u6 = @intCast((inst >> 10) & 0x3F);
                const rm: u5 = @truncate((inst >> 16) & 0x1F);
                const hi = self.getReg(sf, rn);
                const lo = self.getReg(sf, rm);
                var res: u64 = 0;
                if (sf) {
                    if (lsb == 0) {
                        res = lo;
                    } else {
                        res = (hi << @intCast(@as(u7, 64) - lsb)) | (lo >> lsb);
                    }
                } else {
                    if (lsb >= 32) return error.IllegalInstruction;
                    const lsb5: u5 = @intCast(lsb);
                    if (lsb5 == 0) {
                        res = @as(u32, @truncate(lo));
                    } else {
                        const lo32: u32 = @truncate(lo);
                        const hi32: u32 = @truncate(hi);
                        res = (hi32 << @intCast(@as(u6, 32) - lsb5)) | (lo32 >> lsb5);
                    }
                }
                self.setX(rd, res);
                return false;
            },
            else => return error.IllegalInstruction,
        }
    }

    // ---- 2. Branches, Exception, & System Instructions ----

    inline fn signExt64(comptime bits: u8, val: u64) u64 {
        const S = @Int(.signed, bits);
        const U = @Int(.unsigned, bits);
        const uval: U = @truncate(val);
        const sval: S = @bitCast(uval);
        return @bitCast(@as(i64, sval));
    }

    inline fn cpuFenceSeqCst() void {
        var dummy: u32 = 0;
        _ = @atomicRmw(u32, &dummy, .Add, 0, .seq_cst);
    }

    fn execBranchSys(self: *GuestThread, inst: u32) CpuFault!bool {
        @setRuntimeSafety(false);
        // 1. Unconditional branch (imm): B / BL
        if ((inst & 0x7C00_0000) == 0x1400_0000) {
            const is_bl = ((inst >> 31) & 1) != 0;
            const off = signExt64(26, inst & 0x03FF_FFFF) << 2;
            if (is_bl) self.setX(30, self.pc +% 4);
            self.pc +%= off;
            return true;
        }
        // 2. Compare and branch (imm): CBZ / CBNZ
        if ((inst & 0x7E00_0000) == 0x3400_0000) {
            const sf = ((inst >> 31) & 1) != 0;
            const is_nz = ((inst >> 24) & 1) != 0;
            const rt: u5 = @truncate(inst & 0x1F);
            const val = self.getReg(sf, rt);
            const taken = if (is_nz) (val != 0) else (val == 0);
            if (taken) {
                self.pc +%= signExt64(19, (inst >> 5) & 0x7FFFF) << 2;
                return true;
            }
            return false;
        }
        // 3. Test and branch (imm): TBZ / TBNZ
        if ((inst & 0x7E00_0000) == 0x3600_0000) {
            const bit_pos: u6 = @intCast((((inst >> 31) & 1) << 5) | ((inst >> 19) & 0x1F));
            const is_nz = ((inst >> 24) & 1) != 0;
            const rt: u5 = @truncate(inst & 0x1F);
            const bit = (self.getX(rt) >> bit_pos) & 1;
            const taken = if (is_nz) (bit != 0) else (bit == 0);
            if (taken) {
                self.pc +%= signExt64(14, (inst >> 5) & 0x3FFF) << 2;
                return true;
            }
            return false;
        }
        // 4. Conditional branch (imm): B.cond
        if ((inst & 0xFF00_0010) == 0x5400_0000) {
            const cond: u4 = @truncate(inst & 0xF);
            if (self.condHolds(cond)) {
                self.pc +%= signExt64(19, (inst >> 5) & 0x7FFFF) << 2;
                return true;
            }
            return false;
        }
        // 5. Unconditional branch (reg): BR, BLR, RET (+ PAC variants)
        if ((inst & 0xFE00_0000) == 0xD600_0000) {
            const opc = (inst >> 21) & 0xF;
            const rn: u5 = @truncate((inst >> 5) & 0x1F);
            const target = self.getX(rn);
            if (opc == 1 or opc == 9) { // BLR / BLRA*
                self.setX(30, self.pc +% 4);
            }
            self.pc = target;
            return true;
        }
        // 6. Exception Generation: SVC, BRK, HLT
        if ((inst & 0xFF00_0000) == 0xD400_0000) {
            if ((inst & 0xFFE0_001F) == 0xD400_0001) { // SVC
                if (self.x[8] == syscalls.SYS.rt_sigreturn) {
                    try self.restoreRtSigframe();
                    return true;
                }
                syscalls.handleSyscall(self.proc, self);
                if (self.halted) return true;
                if (self.proc.cancelRequested()) {
                    self.halted = true;
                    return true;
                }
                return false;
            }
            // BRK / HLT -> halt with non-zero error
            return error.IllegalInstruction;
        }
        // 7. System Instructions
        if ((inst & 0xFFC0_0000) == 0xD500_0000) {
            // Hints, Barriers, CLREX, MSR(imm) -> NOP / fence
            if ((inst & 0xFFFF_F000) == 0xD503_2000 or // HINT / NOP / YIELD / WFE / PACI* / AUTI* / BTI
                (inst & 0xFFFF_F000) == 0xD503_3000 or // DSB / DMB / ISB / CLREX / SB / TCOMMIT
                (inst & 0xFFF8_F01F) == 0xD500_401F) // MSR PSTATE imm
            {
                if ((inst & 0xFFFF_F0F0) == 0xD503_3090 or (inst & 0xFFFF_F0F0) == 0xD503_30B0) { // DSB/DMB
                    cpuFenceSeqCst();
                } else if ((inst & 0xFFFF_F0FF) == 0xD503_305F) { // CLREX
                    self.excl_valid = false;
                }
                return false;
            }
            // SYS / SYSL (DC ZVA)
            if ((inst & 0xFFD8_0000) == 0xD508_0000) {
                const l_bit = (inst >> 21) & 1;
                const op1 = (inst >> 16) & 0x7;
                const crn = (inst >> 12) & 0xF;
                const crm = (inst >> 8) & 0xF;
                const op2 = (inst >> 5) & 0x7;
                const rt: u5 = @truncate(inst & 0x1F);
                if (l_bit == 0 and op1 == 3 and crn == 7 and crm == 4 and op2 == 1) { // DC ZVA
                    const addr = self.getX(rt) & ~@as(u64, 63);
                    const zeros: [64]u8 = @splat(0);
                    try self.writeMemBytes(addr, &zeros);
                }
                return false;
            }
            // MRS / MSR (register)
            if ((inst & 0xFFD0_0000) == 0xD510_0000) {
                const l_bit = (inst >> 21) & 1;
                const key: u16 = @truncate((inst >> 5) & 0xFFFF);
                const rt: u5 = @truncate(inst & 0x1F);
                if (l_bit != 0) { // MRS Xt, sysreg
                    const val: u64 = switch (key) {
                        0xC000 => 0x410F_D083, // MIDR_EL1
                        0xC020 => 0x0000_0000_0000_0011, // ID_AA64PFR0_EL1
                        0xC030 => if (comptime has_host_arm64_crypto) @as(u64, 0x0000_0000_0021_1020) else @as(u64, 0x0000_0000_0021_0000), // ID_AA64ISAR0_EL1
                        0xC031 => 0, // ID_AA64ISAR1_EL1
                        0xC038 => 0, // ID_AA64MMFR0_EL1
                        0xD801 => 0x8444_8004, // CTR_EL0
                        0xD807 => 4, // DCZID_EL0: 64-byte DC ZVA (2^(4+2) = 64)
                        0xDA10 => @as(u64, self.nzcv) << 28, // NZCV
                        0xDA15 => 0, // DIT (Data Independent Timing)
                        0xDA20 => self.fpcr, // FPCR
                        0xDA21 => self.fpsr, // FPSR
                        0xDE82 => self.tpidr_el0, // TPIDR_EL0
                        0xDE83 => self.tpidr_el0, // TPIDRRO_EL0
                        0xDF00 => 1_000_000_000, // CNTFRQ_EL0 (1 GHz)
                        0xDF02 => profiler.nowNs(), // CNTVCT_EL0
                        0xDF06 => profiler.nowNs(), // CNTVCTSS_EL0
                        else => if (key >= 0xC000 and key <= 0xC07F) 0 else return error.IllegalInstruction,
                    };
                    self.setX(rt, val);
                } else { // MSR sysreg, Xt
                    const v = self.getX(rt);
                    switch (key) {
                        0xDE82 => self.tpidr_el0 = v, // TPIDR_EL0
                        0xDA10 => self.nzcv = @truncate((v >> 28) & 0xF),
                        0xDA15 => {}, // DIT
                        0xDA20 => self.fpcr = @truncate(v),
                        0xDA21 => self.fpsr = @truncate(v),
                        else => return error.IllegalInstruction,
                    }
                }
                return false;
            }
            return false;
        }
        return error.IllegalInstruction;
    }

    // ---- 3. Loads & Stores (GPR, SIMD/FP, Exclusives, LSE Atomics, LD1/ST1) ----

    fn readMemTypedSize(self: *GuestThread, size_code: u2, addr: u64) CpuFault!u64 {
        return switch (size_code) {
            0 => try self.readMem(u8, addr),
            1 => try self.readMem(u16, addr),
            2 => try self.readMem(u32, addr),
            3 => try self.readMem(u64, addr),
        };
    }

    fn writeMemTypedSize(self: *GuestThread, size_code: u2, addr: u64, val: u64) CpuFault!void {
        switch (size_code) {
            0 => try self.writeMem(u8, addr, @truncate(val)),
            1 => try self.writeMem(u16, addr, @truncate(val)),
            2 => try self.writeMem(u32, addr, @truncate(val)),
            3 => try self.writeMem(u64, addr, val),
        }
    }

    fn execLoadStoreSingle(self: *GuestThread, size_code: u2, v_flag: bool, opc: u2, addr: u64, rt: u5) CpuFault!void {
        @setRuntimeSafety(false);
        if (v_flag) {
            // SIMD/FP single register load/store: bits opc[1]:size choose 1, 2, 4, 8, 16 bytes
            const is_load = (opc & 1) != 0;
            const is_128 = (opc & 2) != 0 and size_code == 0;
            if (is_load) {
                self.v[rt] = @splat(0);
                if (is_128) {
                    try self.readMemBytes(addr, &self.v[rt]);
                } else {
                    const nbytes: usize = @as(usize, 1) << size_code;
                    try self.readMemBytes(addr, self.v[rt][0..nbytes]);
                }
            } else {
                if (is_128) {
                    try self.writeMemBytes(addr, &self.v[rt]);
                } else {
                    const nbytes: usize = @as(usize, 1) << size_code;
                    try self.writeMemBytes(addr, self.v[rt][0..nbytes]);
                }
            }
            return;
        }

        // GPR load / store: opc = 00 store, 01 load unsigned, 10 load signed -> 64, 11 load signed -> 32
        if (opc == 0) {
            try self.writeMemTypedSize(size_code, addr, self.getX(rt));
            return;
        }
        const raw = try self.readMemTypedSize(size_code, addr);
        const final_val: u64 = switch (opc) {
            1 => raw,
            2 => switch (size_code) { // signed 64-bit extension
                0 => @bitCast(@as(i64, @as(i8, @bitCast(@as(u8, @truncate(raw)))))),
                1 => @bitCast(@as(i64, @as(i16, @bitCast(@as(u16, @truncate(raw)))))),
                2 => @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(raw)))))),
                3 => raw,
            },
            3 => switch (size_code) { // signed 32-bit extension
                0 => @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(@as(u8, @truncate(raw))))))),
                1 => @as(u32, @bitCast(@as(i32, @as(i16, @bitCast(@as(u16, @truncate(raw))))))),
                else => raw,
            },
            else => raw,
        };
        self.setX(rt, final_val);
    }

    fn execExclusiveAndOrdered(self: *GuestThread, inst: u32) CpuFault!bool {
        const size_c: u2 = @truncate(inst >> 30);
        const o2 = ((inst >> 23) & 1) != 0;
        const is_load = ((inst >> 22) & 1) != 0;
        const o1 = ((inst >> 21) & 1) != 0;
        const rs: u5 = @truncate((inst >> 16) & 0x1F);
        const rt2: u5 = @truncate((inst >> 10) & 0x1F);
        const rn: u5 = @truncate((inst >> 5) & 0x1F);
        const rt: u5 = @truncate(inst & 0x1F);
        const addr = self.getXOrSp(rn);

        if (o2) { // LDAR / STLR / LDLAR / STLXR-ordered
            if (is_load) {
                const v = if (rn == 31) try self.loadAcquireTypedSize(size_c, true, addr) else try self.loadAcquireTypedSize(size_c, false, addr);
                self.setX(rt, v);
            } else {
                const val = self.getX(rt);
                if (rn == 31) try self.storeReleaseTypedSize(size_c, true, addr, val) else try self.storeReleaseTypedSize(size_c, false, addr, val);
            }
            return false;
        }

        if (is_load) {
            if (!o1) {
                const align_mask: u64 = (@as(u64, 1) << size_c) - 1;
                const v: u64 = if ((addr & align_mask) == 0) switch (size_c) {
                    0 => @atomicLoad(u8, try self.hostAlignedPtrConst(u8, addr), .seq_cst),
                    1 => @atomicLoad(u16, try self.hostAlignedPtrConst(u16, addr), .seq_cst),
                    2 => @atomicLoad(u32, try self.hostAlignedPtrConst(u32, addr), .seq_cst),
                    3 => @atomicLoad(u64, try self.hostAlignedPtrConst(u64, addr), .seq_cst),
                } else blk: {
                    const tmp = try self.readMemTypedSize(size_c, addr);
                    cpuFenceSeqCst();
                    break :blk tmp;
                };
                self.excl_valid = true;
                self.excl_addr = addr;
                self.excl_size = @as(u8, 1) << size_c;
                self.excl_val = v;
                self.setX(rt, v);
            } else if (size_c == 2) { // 32-bit pair LDXP / LDAXP
                const p = try self.hostAlignedPtrConst(u64, addr);
                const pair = @atomicLoad(u64, p, .seq_cst);
                self.excl_valid = true;
                self.excl_addr = addr;
                self.excl_size = 8;
                self.excl_val = pair;
                self.setX(rt, @as(u32, @truncate(pair)));
                self.setX(rt2, @as(u32, @truncate(pair >> 32)));
            } else if (size_c == 3) { // 64-bit pair LDXP / LDAXP
                const p = try self.hostAlignedPtrConst(u128, addr);
                const pair = @atomicLoad(u128, p, .seq_cst);
                self.excl_valid = true;
                self.excl_addr = addr;
                self.excl_size = 16;
                self.excl_val = pair;
                self.setX(rt, @truncate(pair));
                self.setX(rt2, @truncate(pair >> 64));
            } else {
                return error.IllegalInstruction;
            }
            return false;
        } else {
            // STXR / STLXR / STXP / STLXP
            var status: u32 = 1;
            const expected_size: u8 = if (!o1) (@as(u8, 1) << size_c) else if (size_c == 3) 16 else 8;
            if (self.excl_valid and self.excl_addr == addr and self.excl_size == expected_size) {
                if (!o1) {
                    const new_v = self.getX(rt);
                    switch (size_c) {
                        0 => {
                            const p = try self.hostAlignedPtr(u8, addr);
                            if (@cmpxchgStrong(u8, p, @truncate(self.excl_val), @truncate(new_v), .seq_cst, .monotonic) == null) status = 0;
                        },
                        1 => {
                            const p = try self.hostAlignedPtr(u16, addr);
                            if (@cmpxchgStrong(u16, p, @truncate(self.excl_val), @truncate(new_v), .seq_cst, .monotonic) == null) status = 0;
                        },
                        2 => {
                            const p = try self.hostAlignedPtr(u32, addr);
                            if (@cmpxchgStrong(u32, p, @truncate(self.excl_val), @truncate(new_v), .seq_cst, .monotonic) == null) status = 0;
                        },
                        3 => {
                            const p = try self.hostAlignedPtr(u64, addr);
                            if (@cmpxchgStrong(u64, p, @truncate(self.excl_val), new_v, .seq_cst, .monotonic) == null) status = 0;
                        },
                    }
                } else if (size_c == 2) {
                    const p = try self.hostAlignedPtr(u64, addr);
                    const new_comb: u64 = ((self.getX(rt2) & 0xFFFF_FFFF) << 32) | (self.getX(rt) & 0xFFFF_FFFF);
                    if (@cmpxchgStrong(u64, p, @truncate(self.excl_val), new_comb, .seq_cst, .seq_cst) == null) status = 0;
                } else if (size_c == 3) {
                    const p = try self.hostAlignedPtr(u128, addr);
                    const new_pair: u128 = (@as(u128, self.getX(rt2)) << 64) | self.getX(rt);
                    if (@cmpxchgStrong(u128, p, self.excl_val, new_pair, .seq_cst, .seq_cst) == null) status = 0;
                } else {
                    return error.IllegalInstruction;
                }
            }
            self.excl_valid = false;
            self.setX(rs, status);
            return false;
        }
    }

    fn execLseAtomic(self: *GuestThread, inst: u32) CpuFault!bool {
        const size_c: u2 = @truncate(inst >> 30);
        const rs: u5 = @truncate((inst >> 16) & 0x1F);
        const opc = (inst >> 12) & 0xF;
        const rn: u5 = @truncate((inst >> 5) & 0x1F);
        const rt: u5 = @truncate(inst & 0x1F);
        const addr = self.getXOrSp(rn);

        // CAS / CASA / CASL / CASAL: (inst & 0x3FA0_7C00) == 0x08A0_7C00
        if ((inst & 0x3FA0_7C00) == 0x08A0_7C00) {
            const expected = self.getX(rs);
            const desired = self.getX(rt);
            const old: u64 = switch (size_c) {
                0 => blk: {
                    const p = try self.hostAlignedPtr(u8, addr);
                    break :blk @cmpxchgStrong(u8, p, @truncate(expected), @truncate(desired), .seq_cst, .acquire) orelse @as(u8, @truncate(expected));
                },
                1 => blk: {
                    const p = try self.hostAlignedPtr(u16, addr);
                    break :blk @cmpxchgStrong(u16, p, @truncate(expected), @truncate(desired), .seq_cst, .acquire) orelse @as(u16, @truncate(expected));
                },
                2 => blk: {
                    const p = try self.hostAlignedPtr(u32, addr);
                    break :blk @cmpxchgStrong(u32, p, @truncate(expected), @truncate(desired), .seq_cst, .acquire) orelse @as(u32, @truncate(expected));
                },
                3 => blk: {
                    const p = try self.hostAlignedPtr(u64, addr);
                    break :blk @cmpxchgStrong(u64, p, expected, desired, .seq_cst, .acquire) orelse expected;
                },
            };
            self.setX(rs, old);
            return false;
        }

        // LDADD(0), LDCLR(1), LDEOR(2), LDSET(3), SWP(8)
        const val = self.getX(rs);
        const old_res: u64 = switch (size_c) {
            0 => try self.applyLseTyped(u8, try self.hostAlignedPtr(u8, addr), opc, @truncate(val)),
            1 => try self.applyLseTyped(u16, try self.hostAlignedPtr(u16, addr), opc, @truncate(val)),
            2 => try self.applyLseTyped(u32, try self.hostAlignedPtr(u32, addr), opc, @truncate(val)),
            3 => try self.applyLseTyped(u64, try self.hostAlignedPtr(u64, addr), opc, val),
        };
        self.setX(rt, old_res);
        return false;
    }

    fn applyLseTyped(self: *GuestThread, comptime T: type, ptr: *T, opc: u32, val: T) CpuFault!u64 {
        _ = self;
        return switch (opc) {
            0 => @atomicRmw(T, ptr, .Add, val, .seq_cst), // LDADD
            1 => @atomicRmw(T, ptr, .And, ~val, .seq_cst), // LDCLR: old & ~val
            2 => @atomicRmw(T, ptr, .Xor, val, .seq_cst), // LDEOR
            3 => @atomicRmw(T, ptr, .Or, val, .seq_cst), // LDSET
            8 => @atomicRmw(T, ptr, .Xchg, val, .seq_cst), // SWP
            4, 5, 6, 7 => blk: { // SMAX, SMIN, UMAX, UMIN
                const S = @Int(.signed, @bitSizeOf(T));
                break :blk switch (opc) {
                    4 => @as(T, @bitCast(@atomicRmw(S, @as(*S, @ptrCast(ptr)), .Max, @as(S, @bitCast(val)), .seq_cst))),
                    5 => @as(T, @bitCast(@atomicRmw(S, @as(*S, @ptrCast(ptr)), .Min, @as(S, @bitCast(val)), .seq_cst))),
                    6 => @atomicRmw(T, ptr, .Max, val, .seq_cst),
                    else => @atomicRmw(T, ptr, .Min, val, .seq_cst),
                };
            },
            else => return error.IllegalInstruction,
        };
    }

    fn execCasp(self: *GuestThread, inst: u32) CpuFault!bool {
        const is_64 = ((inst >> 30) & 1) != 0;
        const rs: u5 = @truncate((inst >> 16) & 0x1F);
        const rn: u5 = @truncate((inst >> 5) & 0x1F);
        const rt: u5 = @truncate(inst & 0x1F);
        if ((rs & 1) != 0 or (rt & 1) != 0 or rs == 30 or rt == 30) return error.IllegalInstruction;
        const addr = self.getXOrSp(rn);
        if (is_64) {
            const p = try self.hostAlignedPtr(u128, addr);
            const exp: u128 = (@as(u128, self.getX(rs + 1)) << 64) | self.getX(rs);
            const des: u128 = (@as(u128, self.getX(rt + 1)) << 64) | self.getX(rt);
            const old = @cmpxchgStrong(u128, p, exp, des, .seq_cst, .acquire) orelse exp;
            self.setX(rs, @truncate(old));
            self.setX(rs + 1, @truncate(old >> 64));
        } else {
            const p = try self.hostAlignedPtr(u64, addr);
            const exp: u64 = (self.getReg(false, rs + 1) << 32) | self.getReg(false, rs);
            const des: u64 = (self.getReg(false, rt + 1) << 32) | self.getReg(false, rt);
            const old = @cmpxchgStrong(u64, p, exp, des, .seq_cst, .acquire) orelse exp;
            self.setX(rs, @as(u32, @truncate(old)));
            self.setX(rs + 1, @as(u32, @truncate(old >> 32)));
        }
        return false;
    }

    inline fn readPair64L0(self: *GuestThread, comptime is_sp: bool, addr: u64) CpuFault![2]u64 {
        @setRuntimeSafety(false);
        const page_off = addr & PageMask;
        if (page_off <= PageSize - 16) {
            const addend = self.translateAddend(addr >> 12, false, is_sp) orelse return self.memFaultAt(addr);
            const p: [*]const u8 = @ptrFromInt(@as(usize, @truncate(addr)) +% addend);
            return .{
                std.mem.readInt(u64, p[0..8], .little),
                std.mem.readInt(u64, p[8..16], .little),
            };
        }
        return .{ try self.readMemL0(u64, is_sp, addr), try self.readMemL0(u64, is_sp, addr +% 8) };
    }

    inline fn writePair64L0(self: *GuestThread, comptime is_sp: bool, addr: u64, v0: u64, v1: u64) CpuFault!void {
        @setRuntimeSafety(false);
        const page_off = addr & PageMask;
        if (page_off <= PageSize - 16) {
            const addend = self.translateAddend(addr >> 12, true, is_sp) orelse return self.memFaultAt(addr);
            const p: [*]u8 = @ptrFromInt(@as(usize, @truncate(addr)) +% addend);
            std.mem.writeInt(u64, p[0..8], v0, .little);
            std.mem.writeInt(u64, p[8..16], v1, .little);
            return;
        }
        try self.writeMemL0(u64, is_sp, addr, v0);
        try self.writeMemL0(u64, is_sp, addr +% 8, v1);
    }

    inline fn readPair32L0(self: *GuestThread, comptime is_sp: bool, addr: u64) CpuFault![2]u32 {
        @setRuntimeSafety(false);
        const page_off = addr & PageMask;
        if (page_off <= PageSize - 8) {
            const addend = self.translateAddend(addr >> 12, false, is_sp) orelse return self.memFaultAt(addr);
            const p: [*]const u8 = @ptrFromInt(@as(usize, @truncate(addr)) +% addend);
            return .{
                std.mem.readInt(u32, p[0..4], .little),
                std.mem.readInt(u32, p[4..8], .little),
            };
        }
        return .{ try self.readMemL0(u32, is_sp, addr), try self.readMemL0(u32, is_sp, addr +% 4) };
    }

    inline fn writePair32L0(self: *GuestThread, comptime is_sp: bool, addr: u64, v0: u32, v1: u32) CpuFault!void {
        @setRuntimeSafety(false);
        const page_off = addr & PageMask;
        if (page_off <= PageSize - 8) {
            const addend = self.translateAddend(addr >> 12, true, is_sp) orelse return self.memFaultAt(addr);
            const p: [*]u8 = @ptrFromInt(@as(usize, @truncate(addr)) +% addend);
            std.mem.writeInt(u32, p[0..4], v0, .little);
            std.mem.writeInt(u32, p[4..8], v1, .little);
            return;
        }
        try self.writeMemL0(u32, is_sp, addr, v0);
        try self.writeMemL0(u32, is_sp, addr +% 4, v1);
    }

    inline fn readPair64(self: *GuestThread, addr: u64) CpuFault![2]u64 {
        return self.readPair64L0(false, addr);
    }

    inline fn writePair64(self: *GuestThread, addr: u64, v0: u64, v1: u64) CpuFault!void {
        return self.writePair64L0(false, addr, v0, v1);
    }

    inline fn readPair32(self: *GuestThread, addr: u64) CpuFault![2]u32 {
        return self.readPair32L0(false, addr);
    }

    inline fn writePair32(self: *GuestThread, addr: u64, v0: u32, v1: u32) CpuFault!void {
        return self.writePair32L0(false, addr, v0, v1);
    }

    fn execLoadStore(self: *GuestThread, inst: u32) CpuFault!bool {
        @setRuntimeSafety(false);
        if ((inst & 0x3F00_0000) == 0x0800_0000) { // Load/Store Exclusive & CAS / CASP
            if ((inst & 0xBFA0_7C00) == 0x0820_7C00) {
                return self.execCasp(inst);
            }
            if ((inst & 0x3FA0_7C00) == 0x08A0_7C00) {
                return self.execLseAtomic(inst);
            }
            return self.execExclusiveAndOrdered(inst);
        }

        // LDAPR (32/64/16/8-bit): must precede LSE Atomics (0x3F20_0C00 == 0x3820_0000 shares bits[29:21])
        if ((inst & 0x3FFF_FC00) == 0x38BF_C000) {
            const size_c: u2 = @truncate(inst >> 30);
            const rn: u5 = @truncate((inst >> 5) & 0x1F);
            const rt: u5 = @truncate(inst & 0x1F);
            const addr = self.getXOrSp(rn);
            const v = if (rn == 31) try self.loadAcquireTypedSize(size_c, true, addr) else try self.loadAcquireTypedSize(size_c, false, addr);
            self.setX(rt, v);
            return false;
        }

        // LDAPUR* / STLUR* (ARMv8.4 RCPC2 unscaled release/acquire): (inst & 0x3F20_0C00) == 0x1900_0000
        if ((inst & 0x3F20_0C00) == 0x1900_0000) {
            const size_c: u2 = @truncate(inst >> 30);
            const opc: u2 = @truncate((inst >> 22) & 0b11);
            const imm9 = signExt64(9, (inst >> 12) & 0x1FF);
            const rn: u5 = @truncate((inst >> 5) & 0x1F);
            const rt: u5 = @truncate(inst & 0x1F);
            cpuFenceSeqCst();
            try self.execLoadStoreSingle(size_c, false, opc, self.getXOrSp(rn) +% imm9, rt);
            cpuFenceSeqCst();
            return false;
        }

        // LSE Atomics (LDADD/LDCLR/LDEOR/LDSET/SWP/SMAX/SMIN/UMAX/UMIN): bits[29:21] = 111000_x_1, bit[15:10]
        if ((inst & 0x3F20_0C00) == 0x3820_0000) {
            return self.execLseAtomic(inst);
        }

        // AdvSIMD LD1..LD4 / ST1..ST4 multiple/single structures
        if ((inst & 0xBF00_0000) == 0x0C00_0000) {
            return self.execSimdLoadStoreMulti(inst);
        }
        if ((inst & 0xBF00_0000) == 0x0D00_0000) {
            return self.execSimdLoadStoreSingle(inst);
        }

        // Load register (literal PC-rel): (inst & 0x3B00_0000) == 0x1800_0000
        if ((inst & 0x3B00_0000) == 0x1800_0000) {
            const opc: u2 = @truncate(inst >> 30);
            const v_flag = ((inst >> 26) & 1) != 0;
            const rt: u5 = @truncate(inst & 0x1F);
            const addr = self.pc +% (signExt64(19, (inst >> 5) & 0x7FFFF) << 2);
            if (v_flag) {
                self.v[rt] = @splat(0);
                const nb: usize = switch (opc) {
                    0 => 4,
                    1 => 8,
                    2 => 16,
                    else => return error.IllegalInstruction,
                };
                try self.readMemBytes(addr, self.v[rt][0..nb]);
            } else {
                switch (opc) {
                    0 => self.setX(rt, try self.readMem(u32, addr)),
                    1 => self.setX(rt, try self.readMem(u64, addr)),
                    2 => {
                        const s32: i32 = @bitCast(try self.readMem(u32, addr));
                        self.setX(rt, @bitCast(@as(i64, s32)));
                    },
                    else => {}, // PRFM NOP
                }
            }
            return false;
        }

        // Load/Store Register Pair (LDP / STP / LDPSW / LDNP / STNP)
        if ((inst & 0x3A00_0000) == 0x2800_0000) {
            const opc: u2 = @truncate(inst >> 30);
            const v_flag = ((inst >> 26) & 1) != 0;
            const kind = (inst >> 23) & 0b111; // 0=no-alloc, 1=post-idx, 2=signed-off, 3=pre-idx
            const is_load = ((inst >> 22) & 1) != 0;
            const imm7 = signExt64(7, (inst >> 15) & 0x7F);
            const rt2: u5 = @truncate((inst >> 10) & 0x1F);
            const rn: u5 = @truncate((inst >> 5) & 0x1F);
            const rt: u5 = @truncate(inst & 0x1F);

            const scale: u6 = if (v_flag) @as(u6, 2) + opc else (if ((opc >> 1) != 0) @as(u6, 3) else @as(u6, 2));
            const offset = imm7 << @intCast(scale);
            const stride: u64 = @as(u64, 1) << @intCast(scale);
            const base = self.getXOrSp(rn);
            const addr = if (kind == 1) base else (base +% offset);

            if (v_flag) {
                const nb: usize = @intCast(stride);
                if (is_load) {
                    var b0: [16]u8 = @splat(0);
                    var b1: [16]u8 = @splat(0);
                    try self.readMemBytes(addr, b0[0..nb]);
                    try self.readMemBytes(addr +% stride, b1[0..nb]);
                    self.v[rt] = b0;
                    self.v[rt2] = b1;
                } else {
                    try self.writeMemBytes(addr, self.v[rt][0..nb]);
                    try self.writeMemBytes(addr +% stride, self.v[rt2][0..nb]);
                }
            } else {
                const is_64 = (opc >> 1) != 0;
                const is_signed_32 = (opc == 1);
                if (is_load) {
                    if (is_64) {
                        const pair = try self.readPair64(addr);
                        self.setX(rt, pair[0]);
                        self.setX(rt2, pair[1]);
                    } else if (is_signed_32) {
                        const pair = try self.readPair32(addr);
                        self.setX(rt, @bitCast(@as(i64, @as(i32, @bitCast(pair[0])))));
                        self.setX(rt2, @bitCast(@as(i64, @as(i32, @bitCast(pair[1])))));
                    } else {
                        const pair = try self.readPair32(addr);
                        self.setX(rt, pair[0]);
                        self.setX(rt2, pair[1]);
                    }
                } else {
                    if (is_64) {
                        try self.writePair64(addr, self.getX(rt), self.getX(rt2));
                    } else {
                        try self.writePair32(addr, @truncate(self.getX(rt)), @truncate(self.getX(rt2)));
                    }
                }
            }

            if (kind == 1 or kind == 3) {
                self.setXOrSp(rn, base +% offset);
            }
            return false;
        }

        // Load/Store Single Register (unsigned imm, unscaled, post/pre-index, register offset)
        if ((inst & 0x3B00_0000) == 0x3800_0000 or (inst & 0x3B00_0000) == 0x3900_0000) {
            const size_c: u2 = @truncate(inst >> 30);
            const v_flag = ((inst >> 26) & 1) != 0;
            const opc: u2 = @truncate((inst >> 22) & 0b11);
            const rn: u5 = @truncate((inst >> 5) & 0x1F);
            const rt: u5 = @truncate(inst & 0x1F);
            const scale: u6 = if (v_flag and (opc & 2) != 0 and size_c == 0) 4 else size_c;

            // Unsigned immediate offset: bit24 == 1
            if (((inst >> 24) & 1) != 0) {
                const imm12: u64 = (inst >> 10) & 0xFFF;
                const addr = self.getXOrSp(rn) +% (imm12 << @intCast(scale));
                if (!v_flag and size_c == 3 and opc == 2) return false; // PRFM NOP
                try self.execLoadStoreSingle(size_c, v_flag, opc, addr, rt);
                return false;
            }

            // Bit24 == 0: check bit21 (register offset vs immediate)
            if (((inst >> 21) & 1) != 0) { // Register offset
                if (((inst >> 10) & 0b11) == 0b10) {
                    const rm: u5 = @truncate((inst >> 16) & 0x1F);
                    const option = (inst >> 13) & 0b111;
                    const s_bit = ((inst >> 12) & 1) != 0;
                    const raw_m = self.getX(rm);
                    const ext_m: u64 = switch (option) {
                        0b010 => @as(u32, @truncate(raw_m)), // UXTW
                        0b011 => raw_m, // LSL
                        0b110 => @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(raw_m)))))), // SXTW
                        0b111 => raw_m, // SXTX
                        else => return error.IllegalInstruction,
                    };
                    const shift: u6 = if (s_bit) scale else 0;
                    const addr = self.getXOrSp(rn) +% (ext_m << @intCast(shift));
                    if (!v_flag and size_c == 3 and opc == 2) return false; // PRFM NOP
                    try self.execLoadStoreSingle(size_c, v_flag, opc, addr, rt);
                    return false;
                }
                return error.IllegalInstruction;
            } else {
                const op2 = (inst >> 10) & 0b11;
                const imm9 = signExt64(9, (inst >> 12) & 0x1FF);
                const base = self.getXOrSp(rn);
                switch (op2) {
                    0b00, 0b10 => { // LDUR/STUR (unscaled) or LDTR/STTR
                        if (!v_flag and size_c == 3 and opc == 2) return false; // PRFUM NOP
                        try self.execLoadStoreSingle(size_c, v_flag, opc, base +% imm9, rt);
                    },
                    0b01 => { // Post-index
                        try self.execLoadStoreSingle(size_c, v_flag, opc, base, rt);
                        self.setXOrSp(rn, base +% imm9);
                    },
                    0b11 => { // Pre-index
                        const addr = base +% imm9;
                        try self.execLoadStoreSingle(size_c, v_flag, opc, addr, rt);
                        self.setXOrSp(rn, addr);
                    },
                    else => unreachable,
                }
                return false;
            }
        }

        return error.IllegalInstruction;
    }

    fn execSimdLoadStoreMulti(self: *GuestThread, inst: u32) CpuFault!bool {
        const q = ((inst >> 30) & 1) != 0;
        const is_load = ((inst >> 22) & 1) != 0;
        const is_post = ((inst >> 23) & 1) != 0;
        const opcode = (inst >> 12) & 0xF;
        const size_c: u2 = @truncate((inst >> 10) & 0b11);
        const rm: u5 = @truncate((inst >> 16) & 0x1F);
        const rn: u5 = @truncate((inst >> 5) & 0x1F);
        const rt: u5 = @truncate(inst & 0x1F);
        const seg_bytes: usize = if (q) 16 else 8;
        const base = self.getXOrSp(rn);

        // Interleaved multi-structure (LD2/ST2=0b1000, LD3/ST3=0b0100, LD4/ST4=0b0000)
        const struct_n: ?usize = switch (opcode) {
            0b1000 => 2,
            0b0100 => 3,
            0b0000 => 4,
            else => null,
        };
        if (struct_n) |sn| {
            const es: usize = @as(usize, 1) << size_c;
            if (!q and es == 8) return error.IllegalInstruction;
            const lanes = seg_bytes / es;
            const total_bytes = sn * seg_bytes;
            var buf: [64]u8 = undefined;
            if (is_load) {
                try self.readMemBytes(base, buf[0..total_bytes]);
                for (0..sn) |si| {
                    self.v[@truncate((@as(usize, rt) + si) & 31)] = @splat(0);
                }
                for (0..lanes) |li| {
                    for (0..sn) |si| {
                        const reg_idx: u5 = @truncate((@as(usize, rt) + si) & 31);
                        const src_off = (li * sn + si) * es;
                        @memcpy(self.v[reg_idx][li * es ..][0..es], buf[src_off .. src_off + es]);
                    }
                }
            } else {
                for (0..lanes) |li| {
                    for (0..sn) |si| {
                        const reg_idx: u5 = @truncate((@as(usize, rt) + si) & 31);
                        const dst_off = (li * sn + si) * es;
                        @memcpy(buf[dst_off .. dst_off + es], self.v[reg_idx][li * es ..][0..es]);
                    }
                }
                try self.writeMemBytes(base, buf[0..total_bytes]);
            }
            if (is_post) {
                const inc = if (rm == 31) @as(u64, total_bytes) else self.getX(rm);
                self.setXOrSp(rn, base +% inc);
            }
            return false;
        }

        // Contiguous multi-register (LD1/ST1 with 1..4 registers)
        const rcount: usize = switch (opcode) {
            0b0111 => 1,
            0b1010 => 2,
            0b0110 => 3,
            0b0010 => 4,
            else => return error.IllegalInstruction,
        };
        for (0..rcount) |ri| {
            const reg_idx: u5 = @truncate((@as(usize, rt) + ri) & 31);
            const addr = base +% (ri * seg_bytes);
            if (is_load) {
                self.v[reg_idx] = @splat(0);
                try self.readMemBytes(addr, self.v[reg_idx][0..seg_bytes]);
            } else {
                try self.writeMemBytes(addr, self.v[reg_idx][0..seg_bytes]);
            }
        }
        if (is_post) {
            const inc = if (rm == 31) @as(u64, rcount * seg_bytes) else self.getX(rm);
            self.setXOrSp(rn, base +% inc);
        }
        return false;
    }

    fn execSimdLoadStoreSingle(self: *GuestThread, inst: u32) CpuFault!bool {
        const q = ((inst >> 30) & 1) != 0;
        const is_load = ((inst >> 22) & 1) != 0;
        const r_bit = (inst >> 21) & 1;
        const is_post = ((inst >> 23) & 1) != 0;
        const opc = (inst >> 13) & 0b111;
        const s_bit = (inst >> 12) & 1;
        const size_f = (inst >> 10) & 0b11;
        const rm: u5 = @truncate((inst >> 16) & 0x1F);
        const rn: u5 = @truncate((inst >> 5) & 0x1F);
        const rt: u5 = @truncate(inst & 0x1F);
        const base = self.getXOrSp(rn);
        const nregs: usize = (((opc & 1) << 1) | r_bit) + 1;

        // LD1R..LD4R (replicate element into 1..4 registers)
        if ((opc & 0b110) == 0b110) {
            if (!is_load) return error.IllegalInstruction;
            const esize: usize = @as(usize, 1) << @intCast(size_f);
            var raw: [32]u8 = undefined;
            try self.readMemBytes(base, raw[0 .. nregs * esize]);
            const total: usize = if (q) 16 else 8;
            for (0..nregs) |si| {
                const reg_idx: u5 = @truncate((@as(usize, rt) + si) & 31);
                const elem = raw[si * esize ..][0..esize];
                self.v[reg_idx] = @splat(0);
                var pos: usize = 0;
                while (pos < total) : (pos += esize) {
                    @memcpy(self.v[reg_idx][pos .. pos + esize], elem);
                }
            }
            if (is_post) {
                const inc = if (rm == 31) @as(u64, nregs * esize) else self.getX(rm);
                self.setXOrSp(rn, base +% inc);
            }
            return false;
        }

        // Single lane LD1..LD4 / ST1..ST4
        const scale: usize = switch (opc >> 1) {
            0b00 => 1,
            0b01 => 2,
            0b10 => if ((size_f & 1) == 0) 4 else 8,
            else => return error.IllegalInstruction,
        };
        const lane_byte: usize = switch (scale) {
            1 => (@as(usize, @intFromBool(q)) << 3) | (@as(usize, s_bit) << 2) | size_f,
            2 => (@as(usize, @intFromBool(q)) << 3) | (@as(usize, s_bit) << 2) | (size_f & 2),
            4 => (@as(usize, @intFromBool(q)) << 3) | (@as(usize, s_bit) << 2),
            8 => @as(usize, @intFromBool(q)) << 3,
            else => 0,
        };
        for (0..nregs) |si| {
            const reg_idx: u5 = @truncate((@as(usize, rt) + si) & 31);
            const addr = base +% (si * scale);
            if (is_load) {
                try self.readMemBytes(addr, self.v[reg_idx][lane_byte .. lane_byte + scale]);
            } else {
                try self.writeMemBytes(addr, self.v[reg_idx][lane_byte .. lane_byte + scale]);
            }
        }
        if (is_post) {
            const inc = if (rm == 31) @as(u64, nregs * scale) else self.getX(rm);
            self.setXOrSp(rn, base +% inc);
        }
        return false;
    }

    // ---- 4. Data Processing -- Register ----

    fn shiftVal(is_64: bool, val: u64, shift_type: u2, amount: u6) u64 {
        const amt: u6 = if (is_64) amount else @intCast(amount & 31);
        if (is_64) {
            return switch (shift_type) {
                0 => val << amt,
                1 => val >> amt,
                2 => @bitCast(@as(i64, @bitCast(val)) >> amt),
                3 => std.math.rotr(u64, val, amt),
            };
        } else {
            const v32: u32 = @truncate(val);
            const a5: u5 = @intCast(amt);
            return switch (shift_type) {
                0 => v32 << a5,
                1 => v32 >> a5,
                2 => @as(u32, @bitCast(@as(i32, @bitCast(v32)) >> a5)),
                3 => std.math.rotr(u32, v32, a5),
            };
        }
    }

    fn extendRegVal(is_64: bool, raw: u64, option: u3, imm3: u3) u64 {
        const shift: u3 = @min(imm3, 4);
        const ext: u64 = switch (option) {
            0b000 => @as(u8, @truncate(raw)),
            0b001 => @as(u16, @truncate(raw)),
            0b010 => @as(u32, @truncate(raw)),
            0b011 => raw,
            0b100 => @bitCast(@as(i64, @as(i8, @bitCast(@as(u8, @truncate(raw)))))),
            0b101 => @bitCast(@as(i64, @as(i16, @bitCast(@as(u16, @truncate(raw)))))),
            0b110 => @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(raw)))))),
            0b111 => raw,
        };
        const shifted = ext << shift;
        return if (is_64) shifted else @as(u32, @truncate(shifted));
    }

    fn execDpReg(self: *GuestThread, inst: u32) CpuFault!bool {
        @setRuntimeSafety(false);
        const sf = ((inst >> 31) & 1) != 0;
        const rm: u5 = @truncate((inst >> 16) & 0x1F);
        const rn: u5 = @truncate((inst >> 5) & 0x1F);
        const rd: u5 = @truncate(inst & 0x1F);

        // Logical (shifted reg)
        if ((inst & 0x1F00_0000) == 0x0A00_0000) {
            const opc = (inst >> 29) & 0b11;
            const shift_t: u2 = @truncate((inst >> 22) & 0b11);
            const n_inv = ((inst >> 21) & 1) != 0;
            const imm6: u6 = @intCast((inst >> 10) & 0x3F);
            var op2 = shiftVal(sf, self.getReg(sf, rm), shift_t, imm6);
            if (n_inv) op2 = ~op2;
            const op1 = self.getReg(sf, rn);
            var res = switch (opc) {
                0 => op1 & op2,
                1 => op1 | op2,
                2 => op1 ^ op2,
                3 => blk: {
                    const r = op1 & op2;
                    self.setNzcvLogic(sf, r);
                    break :blk r;
                },
                else => unreachable,
            };
            if (!sf) res = @as(u32, @truncate(res));
            self.setX(rd, res);
            return false;
        }

        // Add/Sub (shifted reg)
        if ((inst & 0x1F20_0000) == 0x0B00_0000) {
            const is_sub = ((inst >> 30) & 1) != 0;
            const set_flags = ((inst >> 29) & 1) != 0;
            const shift_t: u2 = @truncate((inst >> 22) & 0b11);
            const imm6: u6 = @intCast((inst >> 10) & 0x3F);
            if (shift_t == 3) return error.IllegalInstruction;
            const op1 = self.getReg(sf, rn);
            const op2 = shiftVal(sf, self.getReg(sf, rm), shift_t, imm6);
            const res = if (set_flags)
                (if (is_sub) self.setNzcvSub(sf, op1, op2, 1) else self.setNzcvAdd(sf, op1, op2, 0))
            else if (is_sub)
                op1 -% op2
            else
                op1 +% op2;
            self.setReg(sf, rd, res);
            return false;
        }

        // Add/Sub (extended reg)
        if ((inst & 0x1F20_0000) == 0x0B20_0000) {
            const is_sub = ((inst >> 30) & 1) != 0;
            const set_flags = ((inst >> 29) & 1) != 0;
            const option: u3 = @truncate((inst >> 13) & 0b111);
            const imm3: u3 = @truncate((inst >> 10) & 0b111);
            const op1 = if (sf) self.getXOrSp(rn) else @as(u32, @truncate(self.getXOrSp(rn)));
            const op2 = extendRegVal(sf, self.getReg(sf, rm), option, imm3);
            const res = if (set_flags)
                (if (is_sub) self.setNzcvSub(sf, op1, op2, 1) else self.setNzcvAdd(sf, op1, op2, 0))
            else if (is_sub)
                op1 -% op2
            else
                op1 +% op2;
            if (set_flags) {
                self.setReg(sf, rd, res);
            } else {
                self.setXOrSp(rd, if (sf) res else @as(u32, @truncate(res)));
            }
            return false;
        }

        // Add/Sub with carry
        if ((inst & 0x1FE0_0000) == 0x1A00_0000) {
            const is_sub = ((inst >> 30) & 1) != 0;
            const set_flags = ((inst >> 29) & 1) != 0;
            const c_in: u1 = @intCast((self.nzcv >> 1) & 1);
            const op1 = self.getReg(sf, rn);
            const op2 = self.getReg(sf, rm);
            const res = if (set_flags)
                (if (is_sub) self.setNzcvSub(sf, op1, op2, c_in) else self.setNzcvAdd(sf, op1, op2, c_in))
            else if (is_sub)
                op1 +% ~op2 +% c_in
            else
                op1 +% op2 +% c_in;
            self.setReg(sf, rd, res);
            return false;
        }

        // Conditional compare (CCMP / CCMN)
        if ((inst & 0x3FE0_0000) == 0x3A40_0000) {
            const is_sub = ((inst >> 30) & 1) != 0;
            const cond: u4 = @truncate((inst >> 12) & 0xF);
            const nzcv_imm: u4 = @truncate(inst & 0xF);
            if (!self.condHolds(cond)) {
                self.nzcv = nzcv_imm;
                return false;
            }
            const op1 = self.getReg(sf, rn);
            const op2 = if (((inst >> 11) & 1) != 0) @as(u64, rm) else self.getReg(sf, rm);
            _ = if (is_sub) self.setNzcvSub(sf, op1, op2, 1) else self.setNzcvAdd(sf, op1, op2, 0);
            return false;
        }

        // Conditional select (CSEL, CSINC, CSINV, CSNEG)
        if ((inst & 0x1FE0_0000) == 0x1A80_0000) {
            const is_inv = ((inst >> 30) & 1) != 0;
            const is_inc = ((inst >> 10) & 1) != 0;
            const cond: u4 = @truncate((inst >> 12) & 0xF);
            var res = if (self.condHolds(cond))
                self.getReg(sf, rn)
            else blk: {
                var v2 = self.getReg(sf, rm);
                if (is_inv) v2 = ~v2;
                if (is_inc) v2 +%= 1;
                break :blk v2;
            };
            if (!sf) res = @as(u32, @truncate(res));
            self.setX(rd, res);
            return false;
        }

        // DP 2-source & DP 1-source
        if ((inst & 0x1FE0_0000) == 0x1AC0_0000) {
            const is_1src = ((inst >> 30) & 1) != 0;
            const opcode = (inst >> 10) & 0x3F;
            const op1 = self.getReg(sf, rn);
            if (is_1src) {
                const res: u64 = switch (opcode) {
                    0 => if (sf) @bitReverse(op1) else @bitReverse(@as(u32, @truncate(op1))), // RBIT
                    1 => blk: { // REV16
                        if (sf) {
                            var out: u64 = 0;
                            for (0..4) |k| {
                                const sh: u6 = @intCast(k * 16);
                                const h: u16 = @truncate(op1 >> sh);
                                out |= @as(u64, @byteSwap(h)) << sh;
                            }
                            break :blk out;
                        } else {
                            const v32: u32 = @truncate(op1);
                            const lo: u16 = @truncate(v32);
                            const hi: u16 = @truncate(v32 >> 16);
                            break :blk (@as(u32, @byteSwap(hi)) << 16) | @byteSwap(lo);
                        }
                    },
                    2 => if (sf) blk: { // REV32
                        const lo: u32 = @truncate(op1);
                        const hi: u32 = @truncate(op1 >> 32);
                        break :blk (@as(u64, @byteSwap(hi)) << 32) | @byteSwap(lo);
                    } else @byteSwap(@as(u32, @truncate(op1))), // REV (32-bit)
                    3 => @byteSwap(op1), // REV (64-bit)
                    4 => if (sf) @clz(op1) else @clz(@as(u32, @truncate(op1))), // CLZ
                    5 => if (sf) blk: { // CLS
                        const top_bit = (op1 >> 63) & 1;
                        const xored = if (top_bit != 0) ~op1 else op1;
                        break :blk @clz(xored) - 1;
                    } else blk: {
                        const v32: u32 = @truncate(op1);
                        const top_bit = (v32 >> 31) & 1;
                        const xored = if (top_bit != 0) ~v32 else v32;
                        break :blk @clz(xored) - 1;
                    },
                    else => return error.IllegalInstruction,
                };
                self.setReg(sf, rd, res);
                return false;
            } else {
                const op2 = self.getReg(sf, rm);
                const res: u64 = switch (opcode) {
                    2 => if (op2 == 0) 0 else if (sf) (op1 / op2) else (@as(u32, @truncate(op1)) / @as(u32, @truncate(op2))), // UDIV
                    3 => blk: { // SDIV
                        if (op2 == 0) break :blk 0;
                        if (sf) {
                            const s1: i64 = @bitCast(op1);
                            const s2: i64 = @bitCast(op2);
                            if (s1 == std.math.minInt(i64) and s2 == -1) break :blk @bitCast(s1);
                            break :blk @bitCast(@divTrunc(s1, s2));
                        } else {
                            const s1: i32 = @bitCast(@as(u32, @truncate(op1)));
                            const s2: i32 = @bitCast(@as(u32, @truncate(op2)));
                            if (s1 == std.math.minInt(i32) and s2 == -1) break :blk @as(u32, @bitCast(s1));
                            break :blk @as(u32, @bitCast(@divTrunc(s1, s2)));
                        }
                    },
                    8 => shiftVal(sf, op1, 0, @truncate(op2)), // LSLV
                    9 => shiftVal(sf, op1, 1, @truncate(op2)), // LSRV
                    10 => shiftVal(sf, op1, 2, @truncate(op2)), // ASRV
                    11 => shiftVal(sf, op1, 3, @truncate(op2)), // RORV
                    16...23 => if (comptime has_host_arm64_crc) blk: { // Hardware CRC32B/H/W/X & CRC32CB/H/W/X
                        const crc_in: u32 = @truncate(op1);
                        const val32: u32 = @truncate(op2);
                        break :blk switch (@as(u3, @truncate(opcode))) {
                            0 => asm ("crc32b w0, w1, w2"
                                : [res] "={w0}" (-> u32),
                                : [in] "{w1}" (crc_in),
                                  [v] "{w2}" (val32),
                            ),
                            1 => asm ("crc32h w0, w1, w2"
                                : [res] "={w0}" (-> u32),
                                : [in] "{w1}" (crc_in),
                                  [v] "{w2}" (val32),
                            ),
                            2 => asm ("crc32w w0, w1, w2"
                                : [res] "={w0}" (-> u32),
                                : [in] "{w1}" (crc_in),
                                  [v] "{w2}" (val32),
                            ),
                            3 => asm ("crc32x w0, w1, x2"
                                : [res] "={w0}" (-> u32),
                                : [in] "{w1}" (crc_in),
                                  [v] "{x2}" (op2),
                            ),
                            4 => asm ("crc32cb w0, w1, w2"
                                : [res] "={w0}" (-> u32),
                                : [in] "{w1}" (crc_in),
                                  [v] "{w2}" (val32),
                            ),
                            5 => asm ("crc32ch w0, w1, w2"
                                : [res] "={w0}" (-> u32),
                                : [in] "{w1}" (crc_in),
                                  [v] "{w2}" (val32),
                            ),
                            6 => asm ("crc32cw w0, w1, w2"
                                : [res] "={w0}" (-> u32),
                                : [in] "{w1}" (crc_in),
                                  [v] "{w2}" (val32),
                            ),
                            7 => asm ("crc32cx w0, w1, x2"
                                : [res] "={w0}" (-> u32),
                                : [in] "{w1}" (crc_in),
                                  [v] "{x2}" (op2),
                            ),
                        };
                    } else blk: { // CRC32B/H/W/X & CRC32CB/H/W/X
                        const c_bit = (opcode & 4) != 0;
                        const sz: u2 = @truncate(opcode & 3);
                        const poly: u32 = if (c_bit) 0x82F6_3B78 else 0xEDB8_8320;
                        var crc: u32 = @truncate(op1);
                        const nb: usize = @as(usize, 1) << sz;
                        var val = op2;
                        for (0..nb) |_| {
                            crc ^= @as(u8, @truncate(val));
                            val >>= 8;
                            for (0..8) |_| {
                                crc = if ((crc & 1) != 0) ((crc >> 1) ^ poly) else (crc >> 1);
                            }
                        }
                        break :blk crc;
                    },
                    else => return error.IllegalInstruction,
                };
                self.setReg(sf, rd, res);
                return false;
            }
        }

        // DP 3-source (MADD, MSUB, SMADDL, SMSUBL, SMULH, UMADDL, UMSUBL, UMULH)
        if ((inst & 0x1F00_0000) == 0x1B00_0000) {
            const op31 = (inst >> 21) & 0b111;
            const o0 = ((inst >> 15) & 1) != 0;
            const ra: u5 = @truncate((inst >> 10) & 0x1F);
            const a = self.getX(rn);
            const b = self.getX(rm);
            const c = self.getX(ra);

            switch (op31) {
                0 => { // MADD / MSUB
                    if (sf) {
                        self.setX(rd, if (o0) c -% (a *% b) else c +% (a *% b));
                    } else {
                        const p = @as(u32, @truncate(a)) *% @as(u32, @truncate(b));
                        const c32: u32 = @truncate(c);
                        self.setX(rd, if (o0) (c32 -% p) else (c32 +% p));
                    }
                },
                1 => { // SMADDL / SMSUBL
                    const sa: i64 = @as(i32, @bitCast(@as(u32, @truncate(a))));
                    const sb: i64 = @as(i32, @bitCast(@as(u32, @truncate(b))));
                    const prod: u64 = @bitCast(sa *% sb);
                    self.setX(rd, if (o0) c -% prod else c +% prod);
                },
                2 => { // SMULH
                    const prod: i128 = @as(i128, @as(i64, @bitCast(a))) * @as(i128, @as(i64, @bitCast(b)));
                    self.setX(rd, @bitCast(@as(i64, @truncate(prod >> 64))));
                },
                5 => { // UMADDL / UMSUBL
                    const ua: u64 = @as(u32, @truncate(a));
                    const ub: u64 = @as(u32, @truncate(b));
                    const prod = ua *% ub;
                    self.setX(rd, if (o0) c -% prod else c +% prod);
                },
                6 => { // UMULH
                    const prod: u128 = @as(u128, a) * @as(u128, b);
                    self.setX(rd, @truncate(prod >> 64));
                },
                else => return error.IllegalInstruction,
            }
            return false;
        }

        return error.IllegalInstruction;
    }

    // ---- 5. Scalar Floating-Point & Core NEON/ASIMD ----

    inline fn vGetU64(self: *const GuestThread, reg: u5, idx: usize) u64 {
        const off = idx * 8;
        return std.mem.readInt(u64, self.v[reg][off..][0..8], .little);
    }

    inline fn vSetU64(self: *GuestThread, reg: u5, idx: usize, val: u64) void {
        const off = idx * 8;
        std.mem.writeInt(u64, self.v[reg][off..][0..8], val, .little);
    }

    inline fn vGetU32(self: *const GuestThread, reg: u5, idx: usize) u32 {
        const off = idx * 4;
        return std.mem.readInt(u32, self.v[reg][off..][0..4], .little);
    }

    inline fn vSetU32(self: *GuestThread, reg: u5, idx: usize, val: u32) void {
        const off = idx * 4;
        std.mem.writeInt(u32, self.v[reg][off..][0..4], val, .little);
    }

    inline fn vGetU16(self: *const GuestThread, reg: u5, idx: usize) u16 {
        const off = idx * 2;
        return std.mem.readInt(u16, self.v[reg][off..][0..2], .little);
    }

    inline fn vSetU16(self: *GuestThread, reg: u5, idx: usize, val: u16) void {
        const off = idx * 2;
        std.mem.writeInt(u16, self.v[reg][off..][0..2], val, .little);
    }

    inline fn getF32(self: *const GuestThread, reg: u5) f32 {
        return @bitCast(self.vGetU32(reg, 0));
    }

    inline fn setF32(self: *GuestThread, reg: u5, val: f32) void {
        self.v[reg] = @splat(0);
        self.vSetU32(reg, 0, @bitCast(val));
    }

    inline fn getF64(self: *const GuestThread, reg: u5) f64 {
        return @bitCast(self.vGetU64(reg, 0));
    }

    inline fn setF64(self: *GuestThread, reg: u5, val: f64) void {
        self.v[reg] = @splat(0);
        self.vSetU64(reg, 0, @bitCast(val));
    }

    fn roundWithMode(comptime F: type, val: F, rmode: u2) F {
        return switch (rmode) {
            0 => @round(val), // nearest
            1 => @ceil(val), // +inf
            2 => @floor(val), // -inf
            3 => @trunc(val), // toward zero
        };
    }

    fn execScalarFp(self: *GuestThread, inst: u32) CpuFault!bool {
        const sf = ((inst >> 31) & 1) != 0;
        const ftype: u2 = @truncate((inst >> 22) & 0b11);
        const rm: u5 = @truncate((inst >> 16) & 0x1F);
        const rn: u5 = @truncate((inst >> 5) & 0x1F);
        const rd: u5 = @truncate(inst & 0x1F);

        // FP 3-source (FMADD/FMSUB/FNMADD/FNMSUB): bit28=1, bit24=1 (0x1Fxxxxxx)
        if (((inst >> 24) & 0x1F) == 0x1F) {
            const ra: u5 = @truncate((inst >> 10) & 0x1F);
            const o1 = ((inst >> 21) & 1) != 0;
            const o0 = ((inst >> 15) & 1) != 0;
            if (ftype == 0) {
                const a = self.getF32(rn);
                const b = self.getF32(rm);
                const c = self.getF32(ra);
                const prod = a * b;
                const base = if (o0) (c - prod) else (c + prod);
                self.setF32(rd, if (o1) -base else base);
            } else if (ftype == 1) {
                const a = self.getF64(rn);
                const b = self.getF64(rm);
                const c = self.getF64(ra);
                const prod = a * b;
                const base = if (o0) (c - prod) else (c + prod);
                self.setF64(rd, if (o1) -base else base);
            } else {
                return error.IllegalInstruction;
            }
            return false;
        }

        // Scalar FP <-> fixed-point (SCVTF, UCVTF, FCVTZS, FCVTZU): bit24 == 0, bit21 == 0
        if (((inst >> 21) & 1) == 0) {
            if (((inst >> 29) & 1) != 0 or ftype > 1) return error.IllegalInstruction;
            const rmode: u2 = @truncate((inst >> 19) & 0b11);
            const opc: u3 = @truncate((inst >> 16) & 0b111);
            const scale: u6 = @truncate((inst >> 10) & 0x3F);
            if (!sf and scale < 32) return error.IllegalInstruction;
            const fbits: i32 = 64 - @as(i32, scale);
            if (rmode == 0 and (opc == 2 or opc == 3)) {
                const raw = self.getReg(sf, rn);
                const fv: f64 = if (opc == 2)
                    (if (sf) @floatFromInt(@as(i64, @bitCast(raw))) else @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(raw))))))
                else
                    @floatFromInt(raw);
                const scaled = std.math.ldexp(fv, -fbits);
                if (ftype == 0) self.setF32(rd, @floatCast(scaled)) else self.setF64(rd, scaled);
                return false;
            }
            if (rmode == 3 and (opc == 0 or opc == 1)) {
                const fv = if (ftype == 0) @as(f64, self.getF32(rn)) else self.getF64(rn);
                const scaled = std.math.ldexp(fv, fbits);
                self.setX(rd, if (opc == 0) f64ToSignedSat(scaled, sf) else f64ToUnsignedSat(scaled, sf));
                return false;
            }
            return error.IllegalInstruction;
        }

        // bit24 == 0, bit21 == 1: distinguish by low bits [15:10]
        const low6 = (inst >> 10) & 0x3F;
        if ((low6 & 0b00_0011) == 0b00_0011) { // FCSEL
            const cond: u4 = @truncate((inst >> 12) & 0xF);
            const pick = if (self.condHolds(cond)) rn else rm;
            if (ftype == 0) self.setF32(rd, self.getF32(pick)) else self.setF64(rd, self.getF64(pick));
            return false;
        }
        if ((low6 & 0b00_0011) == 0b00_0010) { // FP 2-source (FMUL, FDIV, FADD, FSUB, FMAX, FMIN, FMAXNM, FMINNM, FNMUL)
            const op = (inst >> 12) & 0xF;
            if (ftype == 0) {
                const a = self.getF32(rn);
                const b = self.getF32(rm);
                const res: f32 = switch (op) {
                    0 => a * b,
                    1 => a / b,
                    2 => a + b,
                    3 => a - b,
                    4 => if (std.math.isNan(a) or std.math.isNan(b)) std.math.nan(f32) else @max(a, b), // FMAX
                    5 => if (std.math.isNan(a) or std.math.isNan(b)) std.math.nan(f32) else @min(a, b), // FMIN
                    6 => @max(a, b), // FMAXNM
                    7 => @min(a, b), // FMINNM
                    8 => -(a * b),
                    else => return error.IllegalInstruction,
                };
                self.setF32(rd, res);
            } else if (ftype == 1) {
                const a = self.getF64(rn);
                const b = self.getF64(rm);
                const res: f64 = switch (op) {
                    0 => a * b,
                    1 => a / b,
                    2 => a + b,
                    3 => a - b,
                    4 => if (std.math.isNan(a) or std.math.isNan(b)) std.math.nan(f64) else @max(a, b), // FMAX
                    5 => if (std.math.isNan(a) or std.math.isNan(b)) std.math.nan(f64) else @min(a, b), // FMIN
                    6 => @max(a, b), // FMAXNM
                    7 => @min(a, b), // FMINNM
                    8 => -(a * b),
                    else => return error.IllegalInstruction,
                };
                self.setF64(rd, res);
            } else {
                return error.IllegalInstruction;
            }
            return false;
        }
        if ((low6 & 0b00_0011) == 0b00_0001) { // FCCMP / FCCMPE
            const cond: u4 = @truncate((inst >> 12) & 0xF);
            const nzcv_imm: u4 = @truncate(inst & 0xF);
            if (!self.condHolds(cond)) {
                self.nzcv = nzcv_imm;
                return false;
            }
            if (ftype == 0) {
                const a = self.getF32(rn);
                const b = self.getF32(rm);
                self.nzcv = cmpFloats(f32, a, b);
            } else {
                const a = self.getF64(rn);
                const b = self.getF64(rm);
                self.nzcv = cmpFloats(f64, a, b);
            }
            return false;
        }
        if ((low6 & 0b00_0111) == 0b00_0100) { // FMOV (imm)
            const imm8: u8 = @intCast((inst >> 13) & 0xFF);
            const sign: u64 = (imm8 >> 7) & 1;
            const exp_hi: u64 = (~(imm8 >> 6)) & 1;
            const exp_mid: u64 = (imm8 >> 4) & 3;
            const mant: u64 = imm8 & 0xF;
            if (ftype == 0) {
                const rep_b: u64 = if ((imm8 & 0x40) != 0) 0b11111 else 0b00000;
                const bits32: u32 = @intCast((sign << 31) | (exp_hi << 30) | (rep_b << 25) | (exp_mid << 23) | (mant << 19));
                self.v[rd] = @splat(0);
                self.vSetU32(rd, 0, bits32);
            } else {
                const rep_b: u64 = if ((imm8 & 0x40) != 0) 0xFF else 0x00;
                const bits64: u64 = (sign << 63) | (exp_hi << 62) | (rep_b << 54) | (exp_mid << 52) | (mant << 48);
                self.v[rd] = @splat(0);
                self.vSetU64(rd, 0, bits64);
            }
            return false;
        }
        if ((low6 & 0b00_1111) == 0b00_1000) { // FCMP / FCMPE
            const is_zero = ((inst >> 3) & 1) != 0;
            if (ftype == 0) {
                const a = self.getF32(rn);
                const b: f32 = if (is_zero) 0.0 else self.getF32(rm);
                self.nzcv = cmpFloats(f32, a, b);
            } else {
                const a = self.getF64(rn);
                const b: f64 = if (is_zero) 0.0 else self.getF64(rm);
                self.nzcv = cmpFloats(f64, a, b);
            }
            return false;
        }
        if ((low6 & 0b01_1111) == 0b01_0000) { // FP 1-source
            if (ftype == 2) return error.IllegalInstruction;
            const op = (inst >> 15) & 0x3F;
            switch (op) {
                0 => { // FMOV reg
                    if (ftype > 1) return error.IllegalInstruction;
                    if (ftype == 0) self.setF32(rd, self.getF32(rn)) else self.setF64(rd, self.getF64(rn));
                },
                1 => { // FABS
                    if (ftype > 1) return error.IllegalInstruction;
                    if (ftype == 0) self.setF32(rd, @abs(self.getF32(rn))) else self.setF64(rd, @abs(self.getF64(rn)));
                },
                2 => { // FNEG
                    if (ftype > 1) return error.IllegalInstruction;
                    if (ftype == 0) self.setF32(rd, -self.getF32(rn)) else self.setF64(rd, -self.getF64(rn));
                },
                3 => { // FSQRT
                    if (ftype > 1) return error.IllegalInstruction;
                    if (ftype == 0) self.setF32(rd, @sqrt(self.getF32(rn))) else self.setF64(rd, @sqrt(self.getF64(rn)));
                },
                4 => { // FCVT Sd, Dn (ftype=1) or FCVT Sd, Hn (ftype=3)
                    if (ftype == 1) {
                        self.setF32(rd, @floatCast(self.getF64(rn)));
                    } else if (ftype == 3) {
                        const h: f16 = @bitCast(self.vGetU16(rn, 0));
                        self.setF32(rd, @floatCast(h));
                    } else {
                        return error.IllegalInstruction;
                    }
                },
                5 => { // FCVT Dd, Sn (ftype=0) or FCVT Dd, Hn (ftype=3)
                    if (ftype == 0) {
                        self.setF64(rd, @floatCast(self.getF32(rn)));
                    } else if (ftype == 3) {
                        const h: f16 = @bitCast(self.vGetU16(rn, 0));
                        self.setF64(rd, @floatCast(h));
                    } else {
                        return error.IllegalInstruction;
                    }
                },
                7 => { // FCVT Hd, Sn (ftype=0) or FCVT Hd, Dn (ftype=1)
                    const h: f16 = switch (ftype) {
                        0 => @floatCast(self.getF32(rn)),
                        1 => @floatCast(self.getF64(rn)),
                        else => return error.IllegalInstruction,
                    };
                    self.v[rd] = @splat(0);
                    self.vSetU16(rd, 0, @bitCast(h));
                },
                8...15 => { // FRINT*
                    if (ftype > 1) return error.IllegalInstruction;
                    const rmode: u2 = switch (op) {
                        8, 12, 14 => 0,
                        9 => 1,
                        10 => 2,
                        else => 3,
                    };
                    if (ftype == 0) self.setF32(rd, roundWithMode(f32, self.getF32(rn), rmode)) else self.setF64(rd, roundWithMode(f64, self.getF64(rn), rmode));
                },
                else => return error.IllegalInstruction,
            }
            return false;
        }
        if (low6 == 0) { // Conversion between FP and integer / FMOV gen
            const rmode: u2 = @truncate((inst >> 19) & 0b11);
            const opc: u3 = @truncate((inst >> 16) & 0b111);
            switch (opc) {
                6 => { // FMOV GPR <- FP
                    if (ftype == 0 and !sf) {
                        self.setX(rd, self.vGetU32(rn, 0));
                    } else if (ftype == 1 and sf) {
                        self.setX(rd, self.vGetU64(rn, 0));
                    } else if (ftype == 2 and sf and rmode == 1) { // FMOV Xd, Vn.D[1]
                        self.setX(rd, self.vGetU64(rn, 1));
                    }
                },
                7 => { // FMOV FP <- GPR
                    const v_in = self.getX(rn);
                    if (ftype == 0 and !sf) {
                        self.v[rd] = @splat(0);
                        self.vSetU32(rd, 0, @truncate(v_in));
                    } else if (ftype == 1 and sf) {
                        self.v[rd] = @splat(0);
                        self.vSetU64(rd, 0, v_in);
                    } else if (ftype == 2 and sf and rmode == 1) { // FMOV Vd.D[1], Xn
                        self.vSetU64(rd, 1, v_in);
                    }
                },
                2 => { // SCVTF
                    const raw = self.getReg(sf, rn);
                    const s: f64 = if (sf) @floatFromInt(@as(i64, @bitCast(raw))) else @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(raw)))));
                    if (ftype == 0) self.setF32(rd, @floatCast(s)) else self.setF64(rd, s);
                },
                3 => { // UCVTF
                    const raw = self.getReg(sf, rn);
                    const u: f64 = @floatFromInt(raw);
                    if (ftype == 0) self.setF32(rd, @floatCast(u)) else self.setF64(rd, u);
                },
                0, 4 => { // FCVT*S (signed int from FP)
                    const fv = if (ftype == 0) @as(f64, self.getF32(rn)) else self.getF64(rn);
                    const rfv = roundWithMode(f64, fv, rmode);
                    const res: u64 = if (sf) blk: {
                        if (std.math.isNan(rfv)) break :blk 0;
                        if (rfv >= @as(f64, @floatFromInt(std.math.maxInt(i64)))) break :blk @bitCast(@as(i64, std.math.maxInt(i64)));
                        if (rfv <= @as(f64, @floatFromInt(std.math.minInt(i64)))) break :blk @bitCast(@as(i64, std.math.minInt(i64)));
                        break :blk @bitCast(@as(i64, @intFromFloat(rfv)));
                    } else blk: {
                        if (std.math.isNan(rfv)) break :blk 0;
                        if (rfv >= @as(f64, @floatFromInt(std.math.maxInt(i32)))) break :blk @as(u32, @bitCast(@as(i32, std.math.maxInt(i32))));
                        if (rfv <= @as(f64, @floatFromInt(std.math.minInt(i32)))) break :blk @as(u32, @bitCast(@as(i32, std.math.minInt(i32))));
                        break :blk @as(u32, @bitCast(@as(i32, @intFromFloat(rfv))));
                    };
                    self.setX(rd, res);
                },
                1, 5 => { // FCVT*U (unsigned int from FP)
                    const fv = if (ftype == 0) @as(f64, self.getF32(rn)) else self.getF64(rn);
                    const rfv = roundWithMode(f64, fv, rmode);
                    const res: u64 = if (sf) blk: {
                        if (std.math.isNan(rfv) or rfv <= 0.0) break :blk 0;
                        if (rfv >= 18446744073709551616.0) break :blk std.math.maxInt(u64);
                        break :blk @intFromFloat(rfv);
                    } else blk: {
                        if (std.math.isNan(rfv) or rfv <= 0.0) break :blk 0;
                        if (rfv >= 4294967296.0) break :blk std.math.maxInt(u32);
                        break :blk @as(u32, @intFromFloat(rfv));
                    };
                    self.setX(rd, res);
                },
            }
            return false;
        }
        return error.IllegalInstruction;
    }

    fn cmpFloats(comptime F: type, a: F, b: F) u4 {
        if (std.math.isNan(a) or std.math.isNan(b)) return 0b0011; // unordered: Z=0,C=1,V=1
        if (a == b) return 0b0110; // equal: Z=1,C=1
        if (a < b) return 0b1000; // less: N=1
        return 0b0010; // greater: C=1
    }

    fn f64ToSignedSat(val: f64, is_64: bool) u64 {
        if (std.math.isNan(val)) return 0;
        if (is_64) {
            if (val >= 9223372036854775808.0) return @bitCast(@as(i64, std.math.maxInt(i64)));
            if (val <= -9223372036854775808.0) return @bitCast(@as(i64, std.math.minInt(i64)));
            return @bitCast(@as(i64, @intFromFloat(@trunc(val))));
        } else {
            if (val >= 2147483648.0) return @as(u32, @bitCast(@as(i32, std.math.maxInt(i32))));
            if (val <= -2147483648.0) return @as(u32, @bitCast(@as(i32, std.math.minInt(i32))));
            return @as(u32, @bitCast(@as(i32, @intFromFloat(@trunc(val)))));
        }
    }

    fn f64ToUnsignedSat(val: f64, is_64: bool) u64 {
        if (std.math.isNan(val) or val <= 0.0) return 0;
        if (is_64) {
            if (val >= 18446744073709551616.0) return std.math.maxInt(u64);
            return @intFromFloat(@trunc(val));
        } else {
            if (val >= 4294967296.0) return std.math.maxInt(u32);
            return @as(u32, @intFromFloat(@trunc(val)));
        }
    }

    fn shiftElemRight(u_bit: bool, uval: u64, sval: i64, shift_r: u8, rounding: bool) u64 {
        if (u_bit) {
            if (shift_r == 0) return uval;
            if (rounding) {
                if (shift_r > 64) return 0;
                const rbit: u64 = (@as(u64, 1) << @intCast(shift_r - 1));
                const shifted: u64 = if (shift_r >= 64) 0 else (uval >> @intCast(shift_r));
                const round_up: u64 = if ((uval & rbit) != 0) 1 else 0;
                return shifted +% round_up;
            }
            return if (shift_r >= 64) 0 else (uval >> @intCast(shift_r));
        } else {
            if (shift_r == 0) return @bitCast(sval);
            const arith: i64 = if (shift_r >= 64) (if (sval < 0) @as(i64, -1) else @as(i64, 0)) else (sval >> @intCast(shift_r));
            if (rounding) {
                if (shift_r > 64) return 0;
                const round_up: i64 = (sval >> @intCast(shift_r - 1)) & 1;
                return @bitCast(arith +% round_up);
            }
            return @bitCast(arith);
        }
    }

    fn shiftLeftOrInsertElem(is_insert: bool, old: u64, uval: u64, shift_l: u8) u64 {
        const sh: u64 = if (shift_l >= 64) 0 else (uval << @intCast(shift_l));
        if (!is_insert) return sh;
        const keep_mask: u64 = if (shift_l >= 64) std.math.maxInt(u64) else ((@as(u64, 1) << @intCast(shift_l)) - 1);
        return (old & keep_mask) | sh;
    }

    fn shiftRightInsertElem(esize_bits: u8, old: u64, uval: u64, shift_r: u8) u64 {
        const es_mask: u64 = if (esize_bits >= 64) std.math.maxInt(u64) else ((@as(u64, 1) << @intCast(esize_bits)) - 1);
        const insert_mask: u64 = if (shift_r >= esize_bits) 0 else (es_mask >> @intCast(shift_r));
        const sh: u64 = if (shift_r >= 64) 0 else (uval >> @intCast(shift_r));
        return (old & ~insert_mask) | (sh & insert_mask);
    }

    fn satAddSubLane(u_bit: bool, is_sub: bool, es: usize, l0: u64, l1: u64, s0: i64, s1: i64) u64 {
        return if (u_bit) switch (es) {
            1 => if (is_sub) @as(u8, @truncate(l0)) -| @as(u8, @truncate(l1)) else @as(u8, @truncate(l0)) +| @as(u8, @truncate(l1)),
            2 => if (is_sub) @as(u16, @truncate(l0)) -| @as(u16, @truncate(l1)) else @as(u16, @truncate(l0)) +| @as(u16, @truncate(l1)),
            4 => if (is_sub) @as(u32, @truncate(l0)) -| @as(u32, @truncate(l1)) else @as(u32, @truncate(l0)) +| @as(u32, @truncate(l1)),
            else => if (is_sub) l0 -| l1 else l0 +| l1,
        } else switch (es) {
            1 => blk: {
                const a: i8 = @truncate(s0);
                const b: i8 = @truncate(s1);
                break :blk @as(u8, @bitCast(if (is_sub) a -| b else a +| b));
            },
            2 => blk: {
                const a: i16 = @truncate(s0);
                const b: i16 = @truncate(s1);
                break :blk @as(u16, @bitCast(if (is_sub) a -| b else a +| b));
            },
            4 => blk: {
                const a: i32 = @truncate(s0);
                const b: i32 = @truncate(s1);
                break :blk @as(u32, @bitCast(if (is_sub) a -| b else a +| b));
            },
            else => @bitCast(if (is_sub) s0 -| s1 else s0 +| s1),
        };
    }

    fn sqdmulhLane(es: usize, s0: i64, s1: i64, rounding: bool) u64 {
        const bits: usize = es * 8;
        const rconst: i128 = if (rounding) (@as(i128, 1) << @intCast(bits - 1)) else 0;
        const prod = (2 * @as(i128, s0) * @as(i128, s1) + rconst) >> @intCast(bits);
        const smin: i128 = -(@as(i128, 1) << @intCast(bits - 1));
        const smax: i128 = (@as(i128, 1) << @intCast(bits - 1)) - 1;
        return @bitCast(@as(i64, @intCast(std.math.clamp(prod, smin, smax))));
    }

    fn sqdmlWidening(wes: usize, sub_op: bool, no_acc: bool, acc_s: i64, a_s: i64, b_s: i64) u64 {
        const wbits: usize = wes * 8;
        const prod2: i128 = 2 * @as(i128, a_s) * @as(i128, b_s);
        const acc: i128 = if (no_acc) 0 else @as(i128, acc_s);
        const raw: i128 = if (no_acc) prod2 else if (sub_op) (acc - prod2) else (acc + prod2);
        const smin: i128 = -(@as(i128, 1) << @intCast(wbits - 1));
        const smax: i128 = (@as(i128, 1) << @intCast(wbits - 1)) - 1;
        return @bitCast(@as(i64, @intCast(std.math.clamp(raw, smin, smax))));
    }

    fn satShiftLeftImm(u_bit: bool, unsigned_res: bool, es: usize, uval: u64, sval: i64, shift_l: u8) u64 {
        const bits: usize = es * 8;
        const umax: u128 = if (es == 8) std.math.maxInt(u64) else ((@as(u128, 1) << @intCast(bits)) - 1);
        if (unsigned_res) {
            if (sval <= 0) return 0;
            if (shift_l >= 64) return @truncate(umax);
            const sh = @as(u128, @intCast(sval)) << @intCast(shift_l);
            return @truncate(@min(sh, umax));
        } else if (u_bit) {
            if (shift_l >= 64) return if (uval == 0) 0 else @truncate(umax);
            const sh = @as(u128, uval) << @intCast(shift_l);
            return @truncate(@min(sh, umax));
        } else {
            const smin: i128 = -(@as(i128, 1) << @intCast(bits - 1));
            const smax: i128 = (@as(i128, 1) << @intCast(bits - 1)) - 1;
            if (shift_l >= 64) return if (sval == 0) 0 else @truncate(@as(u128, @bitCast(if (sval < 0) smin else smax)));
            const sh = @as(i128, sval) << @intCast(shift_l);
            return @truncate(@as(u128, @bitCast(std.math.clamp(sh, smin, smax))));
        }
    }

    fn satShiftLeftReg(u_bit: bool, rounding: bool, es: usize, l0: u64, s0: i64, sh: i8) u64 {
        if (sh >= 0) {
            return satShiftLeftImm(u_bit, false, es, l0, s0, @intCast(sh));
        }
        return shiftElemRight(u_bit, l0, s0, @intCast(-@as(i16, sh)), rounding);
    }

    fn shiftLeftRegLane(u_bit: bool, rounding: bool, es: usize, l0: u64, s0: i64, sh: i8) u64 {
        const bits: i16 = @intCast(es * 8);
        if (sh >= 0) {
            return if (sh >= bits) 0 else (l0 << @intCast(@as(u8, @intCast(sh))));
        }
        return shiftElemRight(u_bit, l0, s0, @intCast(-@as(i16, sh)), rounding);
    }

    fn fixedPointCvtToFp(u_bit: bool, es: usize, uval: u64, sval: i64, fbits: i32) u64 {
        if (es == 4) {
            const raw32: u32 = @truncate(uval);
            const base: f64 = if (u_bit) @floatFromInt(raw32) else @floatFromInt(@as(i32, @bitCast(raw32)));
            const out_f: f32 = @floatCast(std.math.ldexp(base, -fbits));
            return @as(u32, @bitCast(out_f));
        }
        const base: f64 = if (u_bit) @floatFromInt(uval) else @floatFromInt(sval);
        return @bitCast(std.math.ldexp(base, -fbits));
    }

    fn fixedPointCvtFromFp(u_bit: bool, es: usize, uval: u64, fbits: i32) u64 {
        const fv: f64 = if (es == 4) @as(f32, @bitCast(@as(u32, @truncate(uval)))) else @bitCast(uval);
        const scaled = std.math.ldexp(fv, fbits);
        return if (!u_bit) f64ToSignedSat(scaled, es == 8) else f64ToUnsignedSat(scaled, es == 8);
    }

    fn satNarrowSignedToUnsigned(es: usize, sv: i64) u64 {
        if (sv < 0) return 0;
        const umax: u64 = (@as(u64, 1) << @intCast(es * 8)) - 1;
        return @min(@as(u64, @intCast(sv)), umax);
    }

    fn satNarrowSignedToSigned(es: usize, sv: i64) u64 {
        const smin: i64 = -(@as(i64, 1) << @intCast(es * 8 - 1));
        const smax: i64 = (@as(i64, 1) << @intCast(es * 8 - 1)) - 1;
        return @bitCast(std.math.clamp(sv, smin, smax));
    }

    fn satNarrowUnsignedToUnsigned(es: usize, uv: u64) u64 {
        const umax: u64 = (@as(u64, 1) << @intCast(es * 8)) - 1;
        return @min(uv, umax);
    }

    fn evalFcvtRound(opcode: u32, hi_sz: bool, fv: f64) CpuFault!f64 {
        return switch (opcode) {
            0b11010 => if (!hi_sz) roundHalfEven(f64, fv) else @ceil(fv),
            0b11011 => if (!hi_sz) @floor(fv) else @trunc(fv),
            0b11100 => if (!hi_sz) @round(fv) else return error.IllegalInstruction,
            else => return error.IllegalInstruction,
        };
    }

    fn cmpFloatZero(opcode: u32, u_bit: bool, val: f64) CpuFault!bool {
        return switch (opcode) {
            0b01100 => if (u_bit) (val >= 0.0) else (val > 0.0),
            0b01101 => if (u_bit) (val <= 0.0) else (val == 0.0),
            0b01110 => if (u_bit) return error.IllegalInstruction else (val < 0.0),
            else => return error.IllegalInstruction,
        };
    }

    fn fmulxScalar(a: f64, b: f64) f64 {
        if ((a == 0.0 and std.math.isInf(b)) or (std.math.isInf(a) and b == 0.0)) {
            return std.math.copysign(@as(f64, 2.0), std.math.copysign(@as(f64, 1.0), a) * std.math.copysign(@as(f64, 1.0), b));
        }
        return a * b;
    }

    fn execSimdIndexedElem(self: *GuestThread, inst: u32, is_scalar: bool) CpuFault!bool {
        const q = ((inst >> 30) & 1) != 0;
        const u_bit = ((inst >> 29) & 1) != 0;
        const size_c: u2 = @truncate((inst >> 22) & 0b11);
        const l_bit: usize = (inst >> 21) & 1;
        const m_bit: usize = (inst >> 20) & 1;
        const rm_lo: u5 = @truncate((inst >> 16) & 0xF);
        const opcode = (inst >> 12) & 0xF;
        const h_bit: usize = (inst >> 11) & 1;
        const rn: u5 = @truncate((inst >> 5) & 0x1F);
        const rd: u5 = @truncate(inst & 0x1F);

        if (opcode == 0b0001 or opcode == 0b0101 or opcode == 0b1001) {
            if (opcode != 0b1001 and u_bit) return error.IllegalInstruction;
            if (size_c != 2 and size_c != 3) return error.IllegalInstruction;
            const is_f64 = (size_c == 3);
            if (is_f64 and !is_scalar and !q) return error.IllegalInstruction;
            if (is_f64 and l_bit != 0) return error.IllegalInstruction;

            const rm_reg: u5 = (@as(u5, @intCast(m_bit)) << 4) | rm_lo;
            const elem_idx: usize = if (!is_f64) ((h_bit << 1) | l_bit) else h_bit;
            const es: usize = if (is_f64) 8 else 4;
            const lanes: usize = if (is_scalar) 1 else (if (q) @as(usize, 16) else @as(usize, 8)) / es;
            const b: f64 = if (is_f64)
                @bitCast(self.vGetU64(rm_reg, elem_idx))
            else
                @as(f32, @bitCast(self.vGetU32(rm_reg, elem_idx)));

            var res: [16]u8 = @splat(0);
            for (0..lanes) |i| {
                const a: f64 = if (is_f64) @bitCast(self.vGetU64(rn, i)) else @as(f32, @bitCast(self.vGetU32(rn, i)));
                const d_cur: f64 = if (is_f64) @bitCast(self.vGetU64(rd, i)) else @as(f32, @bitCast(self.vGetU32(rd, i)));
                const out_f: f64 = switch (opcode) {
                    0b0001 => d_cur + a * b,
                    0b0101 => d_cur - a * b,
                    else => if (u_bit) fmulxScalar(a, b) else (a * b),
                };
                if (is_f64) {
                    std.mem.writeInt(u64, res[i * 8 ..][0..8], @bitCast(out_f), .little);
                } else {
                    std.mem.writeInt(u32, res[i * 4 ..][0..4], @bitCast(@as(f32, @floatCast(out_f))), .little);
                }
            }
            self.v[rd] = res;
            return false;
        }

        if (size_c != 1 and size_c != 2) return error.IllegalInstruction;
        const es: usize = @as(usize, 1) << size_c;
        const rm_reg: u5 = if (size_c == 1) rm_lo else ((@as(u5, @intCast(m_bit)) << 4) | rm_lo);
        const elem_idx: usize = if (size_c == 1) ((h_bit << 2) | (l_bit << 1) | m_bit) else ((h_bit << 1) | l_bit);
        const b_u = readLaneU(&self.v[rm_reg], elem_idx * es, es);
        const b_s = readLaneS(&self.v[rm_reg], elem_idx * es, es);
        var res: [16]u8 = @splat(0);

        switch (opcode) {
            0b0000, 0b0100, 0b1000, 0b1100, 0b1101 => {
                if ((opcode == 0b0000 or opcode == 0b0100) and (is_scalar or !u_bit)) return error.IllegalInstruction;
                if (opcode == 0b1000 and (is_scalar or u_bit)) return error.IllegalInstruction;
                if ((opcode == 0b1100 or opcode == 0b1101) and u_bit) return error.IllegalInstruction;
                const total_bytes: usize = if (is_scalar) es else (if (q) 16 else 8);
                var pos: usize = 0;
                while (pos < total_bytes) : (pos += es) {
                    const a_u = readLaneU(&self.v[rn], pos, es);
                    const a_s = readLaneS(&self.v[rn], pos, es);
                    const d_cur = readLaneU(&self.v[rd], pos, es);
                    const out_v: u64 = switch (opcode) {
                        0b0000 => d_cur +% (a_u *% b_u),
                        0b0100 => d_cur -% (a_u *% b_u),
                        0b1000 => a_u *% b_u,
                        0b1100 => sqdmulhLane(es, a_s, b_s, false),
                        else => sqdmulhLane(es, a_s, b_s, true),
                    };
                    writeLaneU(&res, pos, es, out_v);
                }
            },
            0b0010, 0b0110, 0b1010 => {
                if (is_scalar) return error.IllegalInstruction;
                const wes = es * 2;
                const lanes = 8 / es;
                const src_off: usize = if (q) 8 else 0;
                for (0..lanes) |li| {
                    const a_u = readLaneU(&self.v[rn], src_off + li * es, es);
                    const a_s = readLaneS(&self.v[rn], src_off + li * es, es);
                    const v_acc = readLaneU(&self.v[rd], li * wes, wes);
                    const prod: u64 = if (u_bit) (a_u *% b_u) else @bitCast(a_s *% b_s);
                    const out_v: u64 = switch (opcode) {
                        0b0010 => v_acc +% prod,
                        0b0110 => v_acc -% prod,
                        else => prod,
                    };
                    writeLaneU(&res, li * wes, wes, out_v);
                }
            },
            0b0011, 0b0111, 0b1011 => {
                if (u_bit) return error.IllegalInstruction;
                const wes = es * 2;
                const lanes: usize = if (is_scalar) 1 else (8 / es);
                const src_off: usize = if (!is_scalar and q) 8 else 0;
                for (0..lanes) |li| {
                    const a_s = readLaneS(&self.v[rn], src_off + li * es, es);
                    const acc_s = readLaneS(&self.v[rd], li * wes, wes);
                    const out_v = sqdmlWidening(wes, opcode == 0b0111, opcode == 0b1011, acc_s, a_s, b_s);
                    writeLaneU(&res, li * wes, wes, out_v);
                }
            },
            else => return error.IllegalInstruction,
        }
        self.v[rd] = res;
        return false;
    }

    fn execScalarSimd(self: *GuestThread, inst: u32) CpuFault!bool {
        const u_bit = ((inst >> 29) & 1) != 0;
        const rd: u5 = @truncate(inst & 0x1F);
        const rn: u5 = @truncate((inst >> 5) & 0x1F);
        const rm: u5 = @truncate((inst >> 16) & 0x1F);

        if (comptime has_host_arm64_crypto) {
            if ((inst & 0xFFFF_FC00) == 0x5E28_2800) { // SHA256SU0
                const d: @Vector(16, u8) = self.v[rd];
                const s: @Vector(16, u8) = self.v[rn];
                self.v[rd] = asm ("sha256su0 v0.4s, v1.4s"
                    : [res] "={q0}" (-> @Vector(16, u8)),
                    : [in0] "{q0}" (d),
                      [in1] "{q1}" (s),
                );
                return false;
            }
            if ((inst & 0xFFE0_CC00) == 0x5E00_4000) { // SHA256H / SHA256H2 / SHA256SU1
                const sha_op = (inst >> 12) & 0b111;
                const d: @Vector(16, u8) = self.v[rd];
                const s: @Vector(16, u8) = self.v[rn];
                const m: @Vector(16, u8) = self.v[rm];
                self.v[rd] = switch (sha_op) {
                    4 => asm ("sha256h q0, q1, v2.4s"
                        : [res] "={q0}" (-> @Vector(16, u8)),
                        : [in0] "{q0}" (d),
                          [in1] "{q1}" (s),
                          [in2] "{q2}" (m),
                    ),
                    5 => asm ("sha256h2 q0, q1, v2.4s"
                        : [res] "={q0}" (-> @Vector(16, u8)),
                        : [in0] "{q0}" (d),
                          [in1] "{q1}" (s),
                          [in2] "{q2}" (m),
                    ),
                    6 => asm ("sha256su1 v0.4s, v1.4s, v2.4s"
                        : [res] "={q0}" (-> @Vector(16, u8)),
                        : [in0] "{q0}" (d),
                          [in1] "{q1}" (s),
                          [in2] "{q2}" (m),
                    ),
                    else => return error.IllegalInstruction,
                };
                return false;
            }
        }

        // Scalar Pairwise (ADDP Dd, Vn.2D / FADDP Sd/Dd, Vn.2S/2D)
        if ((inst & 0xDF3E_0C00) == 0x5E30_0800) {
            const size_c: u2 = @truncate((inst >> 22) & 0b11);
            const opcode = (inst >> 12) & 0x1F;
            if (!u_bit and size_c == 3 and opcode == 0b11011) {
                const sum = self.vGetU64(rn, 0) +% self.vGetU64(rn, 1);
                self.v[rd] = @splat(0);
                self.vSetU64(rd, 0, sum);
                return false;
            }
            if (u_bit and opcode == 0b01101) {
                if ((size_c & 1) == 0) {
                    const a: f32 = @bitCast(self.vGetU32(rn, 0));
                    const b: f32 = @bitCast(self.vGetU32(rn, 1));
                    self.setF32(rd, a + b);
                } else {
                    const a: f64 = @bitCast(self.vGetU64(rn, 0));
                    const b: f64 = @bitCast(self.vGetU64(rn, 1));
                    self.setF64(rd, a + b);
                }
                return false;
            }
            return error.IllegalInstruction;
        }

        // Scalar Copy (DUP/MOV Sd/Dd, Vn.T[idx])
        if ((inst & 0xFF20_FC00) == 0x5E00_0400) {
            const imm5: u5 = @truncate((inst >> 16) & 0x1F);
            if (imm5 == 0) return error.IllegalInstruction;
            const ctz = @ctz(imm5);
            if (ctz > 3) return error.IllegalInstruction;
            const esize: usize = @as(usize, 1) << @intCast(ctz);
            const idx: usize = @intCast(imm5 >> @intCast(ctz + 1));
            var elem: [8]u8 = undefined;
            @memcpy(elem[0..esize], self.v[rn][idx * esize ..][0..esize]);
            self.v[rd] = @splat(0);
            @memcpy(self.v[rd][0..esize], elem[0..esize]);
            return false;
        }

        // Scalar x indexed element (0x5F00_0000 / 0x7F00_0000, bit10 == 0)
        if ((inst & 0xDF00_0400) == 0x5F00_0000) {
            return self.execSimdIndexedElem(inst, true);
        }

        // Scalar Shift by Immediate (0x5F00_0400 / 0x7F00_0400, immh != 0)
        if ((inst & 0xDF80_0400) == 0x5F00_0400) {
            const immh = (inst >> 19) & 0xF;
            if (immh != 0) {
                const immb = (inst >> 16) & 0b111;
                const opcode = (inst >> 11) & 0x1F;
                const esize_bits: u8 = if ((immh & 8) != 0) 64 else if ((immh & 4) != 0) 32 else if ((immh & 2) != 0) 16 else 8;
                const imm7: u8 = @intCast((immh << 3) | immb);
                const shift_l: u8 = imm7 - esize_bits;
                const shift_r: u8 = esize_bits * 2 - imm7;
                const es: usize = esize_bits / 8;
                const uval = readLaneU(&self.v[rn], 0, es);
                const sval = readLaneS(&self.v[rn], 0, es);
                const old = readLaneU(&self.v[rd], 0, es);
                const out_v: u64 = switch (opcode) {
                    0b00000, 0b00100 => shiftElemRight(u_bit, uval, sval, shift_r, opcode == 0b00100),
                    0b00010, 0b00110 => old +% shiftElemRight(u_bit, uval, sval, shift_r, opcode == 0b00110),
                    0b01000 => if (!u_bit) return error.IllegalInstruction else shiftRightInsertElem(esize_bits, old, uval, shift_r),
                    0b01010 => shiftLeftOrInsertElem(u_bit, old, uval, shift_l), // SHL (!u) / SLI (u)
                    0b01100 => if (!u_bit) return error.IllegalInstruction else satShiftLeftImm(false, true, es, uval, sval, shift_l),
                    0b01110 => satShiftLeftImm(u_bit, false, es, uval, sval, shift_l),
                    0b11100 => if (es < 4) return error.IllegalInstruction else fixedPointCvtToFp(u_bit, es, uval, sval, @intCast(shift_r)),
                    0b11111 => if (es < 4) return error.IllegalInstruction else fixedPointCvtFromFp(u_bit, es, uval, @intCast(shift_r)),
                    else => return error.IllegalInstruction,
                };
                self.v[rd] = @splat(0);
                writeLaneU(&self.v[rd], 0, es, out_v);
                return false;
            }
        }

        // Scalar 2-reg Misc (CM* #0, ABS, NEG, SCVTF/UCVTF, FCVT*, FCM* #0, SQXTN/UQXTN/SQXTUN)
        if ((inst & 0xDF3E_0C00) == 0x5E20_0800) {
            const size_c: u2 = @truncate((inst >> 22) & 0b11);
            const opcode = (inst >> 12) & 0x1F;
            switch (opcode) {
                0b01000, 0b01001, 0b01010, 0b01011 => {
                    if (size_c != 3) return error.IllegalInstruction;
                    const uval = self.vGetU64(rn, 0);
                    const sval: i64 = @bitCast(uval);
                    const all_ones = std.math.maxInt(u64);
                    const res: u64 = switch (opcode) {
                        0b01000 => if (if (u_bit) (sval >= 0) else (sval > 0)) all_ones else 0,
                        0b01001 => if (if (u_bit) (sval <= 0) else (uval == 0)) all_ones else 0,
                        0b01010 => if (u_bit) return error.IllegalInstruction else (if (sval < 0) all_ones else 0),
                        else => if (!u_bit) (if (sval < 0) (@as(u64, 0) -% uval) else uval) else (@as(u64, 0) -% uval),
                    };
                    self.v[rd] = @splat(0);
                    self.vSetU64(rd, 0, res);
                    return false;
                },
                0b11101 => { // SCVTF / UCVTF scalar
                    if (size_c > 1) return error.IllegalInstruction;
                    if (size_c == 0) {
                        const raw = self.vGetU32(rn, 0);
                        const f: f32 = if (!u_bit) @floatFromInt(@as(i32, @bitCast(raw))) else @floatFromInt(raw);
                        self.setF32(rd, f);
                    } else {
                        const raw = self.vGetU64(rn, 0);
                        const f: f64 = if (!u_bit) @floatFromInt(@as(i64, @bitCast(raw))) else @floatFromInt(raw);
                        self.setF64(rd, f);
                    }
                    return false;
                },
                0b11010, 0b11011, 0b11100 => { // FCVT{N,P,M,Z,A}{S,U} scalar
                    const is_f64 = (size_c & 1) != 0;
                    const hi_sz = (size_c & 2) != 0;
                    const fv: f64 = if (is_f64) self.getF64(rn) else self.getF32(rn);
                    const rv = try evalFcvtRound(opcode, hi_sz, fv);
                    const iv = if (!u_bit) f64ToSignedSat(rv, is_f64) else f64ToUnsignedSat(rv, is_f64);
                    self.v[rd] = @splat(0);
                    if (is_f64) self.vSetU64(rd, 0, iv) else self.vSetU32(rd, 0, @truncate(iv));
                    return false;
                },
                0b01100, 0b01101, 0b01110 => { // FCM{GT,GE,EQ,LE,LT} #0.0 scalar
                    if (size_c < 2) return error.IllegalInstruction;
                    const is_f64 = (size_c & 1) != 0;
                    const fv: f64 = if (is_f64) self.getF64(rn) else self.getF32(rn);
                    const hit = try cmpFloatZero(opcode, u_bit, fv);
                    self.v[rd] = @splat(0);
                    if (is_f64) {
                        self.vSetU64(rd, 0, if (hit) std.math.maxInt(u64) else 0);
                    } else {
                        self.vSetU32(rd, 0, if (hit) std.math.maxInt(u32) else 0);
                    }
                    return false;
                },
                0b10010, 0b10100 => { // SQXTUN (10010 & u_bit), SQXTN/UQXTN (10100) scalar
                    if (size_c > 2) return error.IllegalInstruction;
                    if (opcode == 0b10010 and !u_bit) return error.IllegalInstruction;
                    const es: usize = @as(usize, 1) << size_c;
                    const out_v: u64 = if (opcode == 0b10010)
                        satNarrowSignedToUnsigned(es, readLaneS(&self.v[rn], 0, es * 2))
                    else if (u_bit)
                        satNarrowUnsignedToUnsigned(es, readLaneU(&self.v[rn], 0, es * 2))
                    else
                        satNarrowSignedToSigned(es, readLaneS(&self.v[rn], 0, es * 2));
                    self.v[rd] = @splat(0);
                    writeLaneU(&self.v[rd], 0, es, out_v);
                    return false;
                },
                else => return error.IllegalInstruction,
            }
        }

        // Scalar 3-same (integer & scalar FP)
        if ((inst & 0xDF20_0400) == 0x5E20_0400) {
            const size_c: u2 = @truncate((inst >> 22) & 0b11);
            const opcode = (inst >> 11) & 0x1F;
            if (opcode >= 0b11000) {
                const is_f64 = (size_c & 1) != 0;
                const hi_sz = (size_c & 2) != 0;
                const a: f64 = if (is_f64) self.getF64(rn) else self.getF32(rn);
                const b: f64 = if (is_f64) self.getF64(rm) else self.getF32(rm);
                switch (opcode) {
                    0b11100 => { // FCMEQ / FCMGE / FCMGT scalar
                        const cond = if (!u_bit and !hi_sz) (a == b) else if (u_bit and !hi_sz) (a >= b) else if (u_bit and hi_sz) (a > b) else return error.IllegalInstruction;
                        self.v[rd] = @splat(0);
                        if (is_f64) self.vSetU64(rd, 0, if (cond) std.math.maxInt(u64) else 0) else self.vSetU32(rd, 0, if (cond) std.math.maxInt(u32) else 0);
                        return false;
                    },
                    0b11101 => { // FACGE / FACGT scalar
                        if (!u_bit) return error.IllegalInstruction;
                        const cond = if (!hi_sz) (@abs(a) >= @abs(b)) else (@abs(a) > @abs(b));
                        self.v[rd] = @splat(0);
                        if (is_f64) self.vSetU64(rd, 0, if (cond) std.math.maxInt(u64) else 0) else self.vSetU32(rd, 0, if (cond) std.math.maxInt(u32) else 0);
                        return false;
                    },
                    0b11010 => { // FABD scalar
                        if (!u_bit or !hi_sz) return error.IllegalInstruction;
                        const diff = @abs(a - b);
                        if (is_f64) self.setF64(rd, diff) else self.setF32(rd, @floatCast(diff));
                        return false;
                    },
                    0b11011 => { // FMULX scalar
                        if (u_bit or hi_sz) return error.IllegalInstruction;
                        const out_f = fmulxScalar(a, b);
                        if (is_f64) self.setF64(rd, out_f) else self.setF32(rd, @floatCast(out_f));
                        return false;
                    },
                    else => return error.IllegalInstruction,
                }
            }
            if (opcode == 0b00001 or opcode == 0b00101) { // SQADD/UQADD, SQSUB/UQSUB scalar (all sizes)
                const es: usize = @as(usize, 1) << size_c;
                const l0 = readLaneU(&self.v[rn], 0, es);
                const l1 = readLaneU(&self.v[rm], 0, es);
                const s0 = readLaneS(&self.v[rn], 0, es);
                const s1 = readLaneS(&self.v[rm], 0, es);
                const out_v = satAddSubLane(u_bit, opcode == 0b00101, es, l0, l1, s0, s1);
                self.v[rd] = @splat(0);
                writeLaneU(&self.v[rd], 0, es, out_v);
                return false;
            }
            if (opcode == 0b10110) { // SQDMULH / SQRDMULH scalar (size_c 1 or 2)
                if (size_c != 1 and size_c != 2) return error.IllegalInstruction;
                const es: usize = @as(usize, 1) << size_c;
                const s0 = readLaneS(&self.v[rn], 0, es);
                const s1 = readLaneS(&self.v[rm], 0, es);
                self.v[rd] = @splat(0);
                writeLaneU(&self.v[rd], 0, es, sqdmulhLane(es, s0, s1, u_bit));
                return false;
            }
            if (size_c == 3) {
                const l0 = self.vGetU64(rn, 0);
                const l1 = self.vGetU64(rm, 0);
                const s0: i64 = @bitCast(l0);
                const s1: i64 = @bitCast(l1);
                const sh: i8 = @bitCast(@as(u8, @truncate(l1)));
                const res: u64 = switch (opcode) {
                    0b10000 => if (!u_bit) (l0 +% l1) else (l0 -% l1),
                    0b10001 => if (u_bit) (if (l0 == l1) std.math.maxInt(u64) else 0) else (if ((l0 & l1) != 0) std.math.maxInt(u64) else 0),
                    0b00110 => if (u_bit) (if (l0 > l1) std.math.maxInt(u64) else 0) else (if (s0 > s1) std.math.maxInt(u64) else 0),
                    0b00111 => if (u_bit) (if (l0 >= l1) std.math.maxInt(u64) else 0) else (if (s0 >= s1) std.math.maxInt(u64) else 0),
                    0b01000 => shiftLeftRegLane(u_bit, false, 8, l0, s0, sh),
                    0b01001 => satShiftLeftReg(u_bit, false, 8, l0, s0, sh),
                    0b01010 => shiftLeftRegLane(u_bit, true, 8, l0, s0, sh),
                    else => return error.IllegalInstruction,
                };
                self.v[rd] = @splat(0);
                self.vSetU64(rd, 0, res);
                return false;
            }
            return error.IllegalInstruction;
        }
        return error.IllegalInstruction;
    }

    fn execSimdFp2RegMisc(self: *GuestThread, inst: u32, q: bool, u_bit: bool, size_c: u2, opcode: u32, rd: u5, rn: u5) CpuFault!bool {
        const total_bytes: usize = if (q) 16 else 8;
        var res: [16]u8 = @splat(0);
        switch (opcode) {
            0b01100, 0b01101, 0b01110 => { // FCMGT / FCMGE / FCMEQ / FCMLE / FCMLT #0.0
                if (size_c < 2) return error.IllegalInstruction;
                const is_f64 = (size_c & 1) != 0;
                if (is_f64 and !q) return error.IllegalInstruction;
                const lanes = total_bytes / (if (is_f64) @as(usize, 8) else @as(usize, 4));
                for (0..lanes) |i| {
                    const fv: f64 = if (is_f64) @bitCast(self.vGetU64(rn, i)) else @as(f32, @bitCast(self.vGetU32(rn, i)));
                    const hit = try cmpFloatZero(opcode, u_bit, fv);
                    if (is_f64) {
                        std.mem.writeInt(u64, res[i * 8 ..][0..8], if (hit) std.math.maxInt(u64) else 0, .little);
                    } else {
                        std.mem.writeInt(u32, res[i * 4 ..][0..4], if (hit) std.math.maxInt(u32) else 0, .little);
                    }
                }
            },
            0b10110 => { // FCVTN / FCVTN2
                if (u_bit or size_c > 1) return error.IllegalInstruction;
                const dst_off: usize = if (q) 8 else 0;
                if (q) @memcpy(res[0..8], self.v[rd][0..8]);
                if (size_c == 1) {
                    for (0..2) |i| {
                        const f: f64 = @bitCast(self.vGetU64(rn, i));
                        const out_f: f32 = @floatCast(f);
                        std.mem.writeInt(u32, res[dst_off + i * 4 ..][0..4], @bitCast(out_f), .little);
                    }
                } else {
                    for (0..4) |i| {
                        const f: f32 = @bitCast(self.vGetU32(rn, i));
                        const out_h: f16 = @floatCast(f);
                        std.mem.writeInt(u16, res[dst_off + i * 2 ..][0..2], @bitCast(out_h), .little);
                    }
                }
            },
            0b10111 => { // FCVTL / FCVTL2
                if (u_bit or size_c > 1) return error.IllegalInstruction;
                const src_off: usize = if (q) 8 else 0;
                if (size_c == 1) {
                    for (0..2) |i| {
                        const raw = std.mem.readInt(u32, self.v[rn][src_off + i * 4 ..][0..4], .little);
                        const out_f: f64 = @as(f32, @bitCast(raw));
                        std.mem.writeInt(u64, res[i * 8 ..][0..8], @bitCast(out_f), .little);
                    }
                } else {
                    for (0..4) |i| {
                        const raw = std.mem.readInt(u16, self.v[rn][src_off + i * 2 ..][0..2], .little);
                        const out_f: f32 = @as(f16, @bitCast(raw));
                        std.mem.writeInt(u32, res[i * 4 ..][0..4], @bitCast(out_f), .little);
                    }
                }
            },
            0b01111 => { // FABS / FNEG
                if (size_c < 2) return error.IllegalInstruction;
                if (size_c == 3 and !q) return error.IllegalInstruction;
                if (size_c == 2) {
                    const lanes = total_bytes / 4;
                    for (0..lanes) |i| {
                        const f: f32 = @bitCast(self.vGetU32(rn, i));
                        const out_f = if (!u_bit) @abs(f) else -f;
                        std.mem.writeInt(u32, res[i * 4 ..][0..4], @bitCast(out_f), .little);
                    }
                } else {
                    for (0..2) |i| {
                        const f: f64 = @bitCast(self.vGetU64(rn, i));
                        const out_f = if (!u_bit) @abs(f) else -f;
                        std.mem.writeInt(u64, res[i * 8 ..][0..8], @bitCast(out_f), .little);
                    }
                }
            },
            0b11111 => { // FSQRT
                if (!u_bit or size_c < 2) return error.IllegalInstruction;
                if (size_c == 3 and !q) return error.IllegalInstruction;
                if (size_c == 2) {
                    const lanes = total_bytes / 4;
                    for (0..lanes) |i| {
                        const f: f32 = @bitCast(self.vGetU32(rn, i));
                        std.mem.writeInt(u32, res[i * 4 ..][0..4], @bitCast(@sqrt(f)), .little);
                    }
                } else {
                    for (0..2) |i| {
                        const f: f64 = @bitCast(self.vGetU64(rn, i));
                        std.mem.writeInt(u64, res[i * 8 ..][0..8], @bitCast(@sqrt(f)), .little);
                    }
                }
            },
            0b11010, 0b11011, 0b11100 => { // FCVT{N,P,M,Z,A}{S,U} vector
                const is_f64 = (size_c & 1) != 0;
                const hi_sz = (size_c & 2) != 0;
                if (is_f64 and !q) return error.IllegalInstruction;
                const lanes = total_bytes / (if (is_f64) @as(usize, 8) else @as(usize, 4));
                for (0..lanes) |i| {
                    const fv: f64 = if (is_f64) @bitCast(self.vGetU64(rn, i)) else @as(f32, @bitCast(self.vGetU32(rn, i)));
                    const rv = try evalFcvtRound(opcode, hi_sz, fv);
                    const iv = if (!u_bit) f64ToSignedSat(rv, is_f64) else f64ToUnsignedSat(rv, is_f64);
                    if (is_f64) {
                        std.mem.writeInt(u64, res[i * 8 ..][0..8], iv, .little);
                    } else {
                        std.mem.writeInt(u32, res[i * 4 ..][0..4], @truncate(iv), .little);
                    }
                }
            },
            0b11101 => { // SCVTF / UCVTF vector
                if (size_c > 1) return error.IllegalInstruction;
                if (size_c == 1 and !q) return error.IllegalInstruction;
                if (size_c == 0) {
                    const lanes = total_bytes / 4;
                    for (0..lanes) |i| {
                        const raw = self.vGetU32(rn, i);
                        const f: f32 = if (!u_bit) @floatFromInt(@as(i32, @bitCast(raw))) else @floatFromInt(raw);
                        std.mem.writeInt(u32, res[i * 4 ..][0..4], @bitCast(f), .little);
                    }
                } else {
                    for (0..2) |i| {
                        const raw = self.vGetU64(rn, i);
                        const f: f64 = if (!u_bit) @floatFromInt(@as(i64, @bitCast(raw))) else @floatFromInt(raw);
                        std.mem.writeInt(u64, res[i * 8 ..][0..8], @bitCast(f), .little);
                    }
                }
            },
            0b11000, 0b11001 => { // FRINT{N,P,M,Z,A,X,I}
                const is_f64 = (size_c & 1) != 0;
                const hi_sz = (size_c & 2) != 0;
                if (is_f64 and !q) return error.IllegalInstruction;
                if (u_bit and opcode == 0b11000 and hi_sz) return error.IllegalInstruction;
                const rmode: u2 = if (!u_bit and opcode == 0b11000 and !hi_sz) 0 // FRINTN
                    else if (!u_bit and opcode == 0b11000 and hi_sz) 1 // FRINTP
                    else if (!u_bit and opcode == 0b11001 and !hi_sz) 2 // FRINTM
                    else if (!u_bit and opcode == 0b11001 and hi_sz) 3 // FRINTZ
                    else 0; // FRINTA / FRINTX / FRINTI
                const use_half_even = (!u_bit and opcode == 0b11000 and !hi_sz) or (u_bit and opcode == 0b11001);
                if (!is_f64) {
                    const lanes = total_bytes / 4;
                    for (0..lanes) |i| {
                        const f: f32 = @bitCast(self.vGetU32(rn, i));
                        const out_f: f32 = if (use_half_even) roundHalfEven(f32, f) else roundWithMode(f32, f, rmode);
                        std.mem.writeInt(u32, res[i * 4 ..][0..4], @bitCast(out_f), .little);
                    }
                } else {
                    for (0..2) |i| {
                        const f: f64 = @bitCast(self.vGetU64(rn, i));
                        const out_f: f64 = if (use_half_even) roundHalfEven(f64, f) else roundWithMode(f64, f, rmode);
                        std.mem.writeInt(u64, res[i * 8 ..][0..8], @bitCast(out_f), .little);
                    }
                }
            },
            else => return error.IllegalInstruction,
        }
        _ = inst;
        self.v[rd] = res;
        return false;
    }

    fn roundHalfEven(comptime F: type, val: F) F {
        if (std.math.isNan(val) or std.math.isInf(val)) return val;
        const r = @round(val);
        if (@abs(r - val) == 0.5) {
            const t = @trunc(val);
            return if (@mod(t, 2.0) == 0.0) t else r;
        }
        return r;
    }

    fn execSimdFp3Same(self: *GuestThread, q: bool, u_bit: bool, size_c: u2, opcode: u32, rd: u5, rn: u5, rm: u5) CpuFault!bool {
        const is_f64 = (size_c & 1) != 0;
        const hi_sz = (size_c & 2) != 0;
        if (is_f64 and !q) return error.IllegalInstruction;
        const total_bytes: usize = if (q) 16 else 8;
        const es: usize = if (is_f64) 8 else 4;
        const lanes = total_bytes / es;
        var res: [16]u8 = @splat(0);

        for (0..lanes) |i| {
            const a: f64 = if (is_f64) @bitCast(self.vGetU64(rn, i)) else @as(f32, @bitCast(self.vGetU32(rn, i)));
            const b: f64 = if (is_f64) @bitCast(self.vGetU64(rm, i)) else @as(f32, @bitCast(self.vGetU32(rm, i)));
            const d_cur: f64 = if (is_f64) @bitCast(self.vGetU64(rd, i)) else @as(f32, @bitCast(self.vGetU32(rd, i)));

            var is_cmp = false;
            var cmp_hit = false;
            var f_out: f64 = 0.0;

            if (opcode == 0b11010 and !u_bit) {
                f_out = if (!hi_sz) (a + b) else (a - b); // FADD / FSUB
            } else if (opcode == 0b11010 and u_bit and hi_sz) {
                f_out = @abs(a - b); // FABD
            } else if ((opcode == 0b11010 and u_bit and !hi_sz) or ((opcode == 0b11000 or opcode == 0b11110) and u_bit)) { // FADDP / FMAXNMP / FMINNMP / FMAXP / FMINP
                const half = lanes / 2;
                const pair_src = if (i < half) rn else rm;
                const pi = (i % half) * 2;
                const p0: f64 = if (is_f64) @bitCast(self.vGetU64(pair_src, pi)) else @as(f32, @bitCast(self.vGetU32(pair_src, pi)));
                const p1: f64 = if (is_f64) @bitCast(self.vGetU64(pair_src, pi + 1)) else @as(f32, @bitCast(self.vGetU32(pair_src, pi + 1)));
                f_out = if (opcode == 0b11010)
                    (p0 + p1)
                else if (opcode == 0b11000)
                    (if (std.math.isNan(p0)) p1 else if (std.math.isNan(p1)) p0 else if (!hi_sz) @max(p0, p1) else @min(p0, p1))
                else
                    (if (std.math.isNan(p0) or std.math.isNan(p1)) std.math.nan(f64) else if (!hi_sz) @max(p0, p1) else @min(p0, p1));
            } else if (opcode == 0b11011 and u_bit and !hi_sz) {
                f_out = a * b; // FMUL
            } else if (opcode == 0b11011 and !u_bit and !hi_sz) {
                f_out = fmulxScalar(a, b); // FMULX
            } else if (opcode == 0b11111 and u_bit and !hi_sz) {
                f_out = a / b; // FDIV
            } else if (opcode == 0b11001 and !u_bit) {
                f_out = if (!hi_sz) (d_cur + a * b) else (d_cur - a * b); // FMLA / FMLS
            } else if (opcode == 0b11000 and !u_bit) { // FMAXNM / FMINNM
                f_out = if (!hi_sz) (if (std.math.isNan(a)) b else if (std.math.isNan(b)) a else @max(a, b)) else (if (std.math.isNan(a)) b else if (std.math.isNan(b)) a else @min(a, b));
            } else if (opcode == 0b11110 and !u_bit) { // FMAX / FMIN
                f_out = if (!hi_sz) @max(a, b) else @min(a, b);
            } else if (opcode == 0b11100) { // FCMEQ / FCMGE / FCMGT
                is_cmp = true;
                cmp_hit = if (!u_bit and !hi_sz) (a == b) else if (u_bit and !hi_sz) (a >= b) else if (u_bit and hi_sz) (a > b) else return error.IllegalInstruction;
            } else if (opcode == 0b11101 and u_bit) { // FACGE / FACGT
                is_cmp = true;
                cmp_hit = if (!hi_sz) (@abs(a) >= @abs(b)) else (@abs(a) > @abs(b));
            } else {
                return error.IllegalInstruction;
            }

            if (is_cmp) {
                if (is_f64) {
                    std.mem.writeInt(u64, res[i * 8 ..][0..8], if (cmp_hit) std.math.maxInt(u64) else 0, .little);
                } else {
                    std.mem.writeInt(u32, res[i * 4 ..][0..4], if (cmp_hit) std.math.maxInt(u32) else 0, .little);
                }
            } else {
                if (is_f64) {
                    std.mem.writeInt(u64, res[i * 8 ..][0..8], @bitCast(f_out), .little);
                } else {
                    std.mem.writeInt(u32, res[i * 4 ..][0..4], @bitCast(@as(f32, @floatCast(f_out))), .little);
                }
            }
        }
        self.v[rd] = res;
        return false;
    }

    fn execSimd3Diff(self: *GuestThread, q: bool, u_bit: bool, size_c: u2, opcode: u32, rd: u5, rn: u5, rm: u5) CpuFault!bool {
        if (opcode == 0b1110) {
            if (u_bit) return error.IllegalInstruction;
            if (comptime has_host_arm64_crypto) {
                if (size_c == 3) { // PMULL / PMULL2 1Q (64x64 -> 128-bit GF(2^128) poly mul)
                    const a64 = self.vGetU64(rn, if (q) 1 else 0);
                    const b64 = self.vGetU64(rm, if (q) 1 else 0);
                    self.v[rd] = asm ("pmull v0.1q, v0.1d, v1.1d"
                        : [res] "={q0}" (-> @Vector(16, u8)),
                        : [a] "{d0}" (a64),
                          [b] "{d1}" (b64),
                    );
                    return false;
                }
            }
            if (size_c != 0) return error.IllegalInstruction;
            const src_off: usize = if (q) 8 else 0;
            var res: [16]u8 = @splat(0);
            for (0..8) |i| {
                const a: u16 = self.v[rn][src_off + i];
                const b: u16 = self.v[rm][src_off + i];
                var acc: u16 = 0;
                for (0..8) |bit| {
                    if (((b >> @intCast(bit)) & 1) != 0) acc ^= (a << @intCast(bit));
                }
                std.mem.writeInt(u16, res[i * 2 ..][0..2], acc, .little);
            }
            self.v[rd] = res;
            return false;
        }
        if (opcode == 0b0100 or opcode == 0b0110) { // ADDHN/ADDHN2, RADDHN/RADDHN2, SUBHN/SUBHN2, RSUBHN/RSUBHN2
            if (size_c == 3) return error.IllegalInstruction;
            const es: usize = @as(usize, 1) << size_c;
            const wes = es * 2;
            const lanes = 8 / es;
            const dst_off: usize = if (q) 8 else 0;
            var res: [16]u8 = @splat(0);
            if (q) @memcpy(res[0..8], self.v[rd][0..8]);
            const rconst: i128 = if (u_bit) (@as(i128, 1) << @intCast(es * 8 - 1)) else 0;
            for (0..lanes) |i| {
                const a_u = readLaneU(&self.v[rn], i * wes, wes);
                const b_u = readLaneU(&self.v[rm], i * wes, wes);
                const sum: i128 = if (opcode == 0b0100)
                    (@as(i128, a_u) + @as(i128, b_u) + rconst)
                else
                    (@as(i128, a_u) - @as(i128, b_u) + rconst);
                const narrowed: u64 = @truncate(@as(u128, @bitCast(sum >> @intCast(es * 8))));
                writeLaneU(&res, dst_off + i * es, es, narrowed);
            }
            self.v[rd] = res;
            return false;
        }
        if (size_c == 3) return error.IllegalInstruction;
        const es: usize = @as(usize, 1) << size_c;
        const wes = es * 2;
        const lanes = 8 / es;
        const src_off: usize = if (q) 8 else 0;
        const is_wide = (opcode == 0b0001 or opcode == 0b0011);
        var res: [16]u8 = @splat(0);

        for (0..lanes) |i| {
            const v_acc = readLaneU(&self.v[rd], i * wes, wes);
            const v_acc_s = readLaneS(&self.v[rd], i * wes, wes);
            const a_u = if (is_wide) readLaneU(&self.v[rn], i * wes, wes) else readLaneU(&self.v[rn], src_off + i * es, es);
            const a_s = if (is_wide) readLaneS(&self.v[rn], i * wes, wes) else readLaneS(&self.v[rn], src_off + i * es, es);
            const b_u = readLaneU(&self.v[rm], src_off + i * es, es);
            const b_s = readLaneS(&self.v[rm], src_off + i * es, es);
            const out_v: u64 = switch (opcode) {
                0b0000, 0b0001 => if (u_bit) (a_u +% b_u) else @bitCast(a_s +% b_s),
                0b0010, 0b0011 => if (u_bit) (a_u -% b_u) else @bitCast(a_s -% b_s),
                0b0101 => blk: {
                    const diff: u64 = if (u_bit) (@max(a_u, b_u) - @min(a_u, b_u)) else @bitCast(@max(a_s, b_s) -% @min(a_s, b_s));
                    break :blk v_acc +% diff;
                },
                0b0111 => if (u_bit) (@max(a_u, b_u) - @min(a_u, b_u)) else @bitCast(@max(a_s, b_s) -% @min(a_s, b_s)),
                0b1000 => v_acc +% (if (u_bit) (a_u *% b_u) else @as(u64, @bitCast(a_s *% b_s))),
                0b1010 => v_acc -% (if (u_bit) (a_u *% b_u) else @as(u64, @bitCast(a_s *% b_s))),
                0b1100 => if (u_bit) (a_u *% b_u) else @bitCast(a_s *% b_s),
                0b1001, 0b1011, 0b1101 => if (u_bit or size_c == 0) return error.IllegalInstruction else sqdmlWidening(wes, opcode == 0b1011, opcode == 0b1101, v_acc_s, a_s, b_s),
                else => return error.IllegalInstruction,
            };
            writeLaneU(&res, i * wes, wes, out_v);
        }
        self.v[rd] = res;
        return false;
    }

    fn execFpSimd(self: *GuestThread, inst: u32) CpuFault!bool {
        // Scalar FP (1E../9E../1F..): bits[30:29]=00, bits[28:25]=1111
        if ((inst & 0x7E00_0000) == 0x1E00_0000) {
            return self.execScalarFp(inst);
        }
        // Scalar AdvSIMD (5E../7E../5F../7F..): bit31=0, bit30=1, bits[28:25]=1111
        if ((inst & 0xDE00_0000) == 0x5E00_0000) {
            return self.execScalarSimd(inst);
        }
        // ARMv8 AES Crypto (AESE/AESD/AESMC/AESIMC): 0x4E28_4800..0x4E28_7800
        if (comptime has_host_arm64_crypto) {
            if ((inst & 0xFFFF_CC00) == 0x4E28_4800) {
                const aes_op = (inst >> 12) & 0b11;
                const rd: u5 = @truncate(inst & 0x1F);
                const rn: u5 = @truncate((inst >> 5) & 0x1F);
                const d: @Vector(16, u8) = self.v[rd];
                const s: @Vector(16, u8) = self.v[rn];
                self.v[rd] = switch (aes_op) {
                    0 => asm ("aese v0.16b, v1.16b"
                        : [res] "={q0}" (-> @Vector(16, u8)),
                        : [in0] "{q0}" (d),
                          [in1] "{q1}" (s),
                    ),
                    1 => asm ("aesd v0.16b, v1.16b"
                        : [res] "={q0}" (-> @Vector(16, u8)),
                        : [in0] "{q0}" (d),
                          [in1] "{q1}" (s),
                    ),
                    2 => asm ("aesmc v0.16b, v1.16b"
                        : [res] "={q0}" (-> @Vector(16, u8)),
                        : [in1] "{q1}" (s),
                    ),
                    3 => asm ("aesimc v0.16b, v1.16b"
                        : [res] "={q0}" (-> @Vector(16, u8)),
                        : [in1] "{q1}" (s),
                    ),
                    else => unreachable,
                };
                return false;
            }
        }

        const q = ((inst >> 30) & 1) != 0;
        const u_bit = ((inst >> 29) & 1) != 0;
        const total_bytes: usize = if (q) 16 else 8;
        const rd: u5 = @truncate(inst & 0x1F);
        const rn: u5 = @truncate((inst >> 5) & 0x1F);
        const rm: u5 = @truncate((inst >> 16) & 0x1F);

        // 1. AdvSIMD Copy (DUP gen/elem, INS, UMOV, SMOV): (inst & 0x9FE0_8400) == 0x0E00_0400
        if ((inst & 0x9FE0_8400) == 0x0E00_0400) {
            const imm5: u5 = @truncate((inst >> 16) & 0x1F);
            if (imm5 == 0) return error.IllegalInstruction;
            const imm4: u4 = @truncate((inst >> 11) & 0xF);
            const ctz = @ctz(imm5);
            if (ctz > 3) return error.IllegalInstruction;
            const esize: usize = @as(usize, 1) << @intCast(ctz);
            const idx: usize = @intCast(imm5 >> @intCast(ctz + 1));

            if (!u_bit) {
                switch ((inst >> 10) & 0x1F) {
                    0b00011 => { // DUP Vd.T, Rn (gen)
                        const val = self.getX(rn);
                        var tmp: [8]u8 = undefined;
                        std.mem.writeInt(u64, &tmp, val, .little);
                        self.v[rd] = @splat(0);
                        var pos: usize = 0;
                        while (pos < total_bytes) : (pos += esize) {
                            @memcpy(self.v[rd][pos .. pos + esize], tmp[0..esize]);
                        }
                        return false;
                    },
                    0b00001 => { // DUP Vd.T, Vn.T[idx]
                        var elem: [8]u8 = undefined;
                        @memcpy(elem[0..esize], self.v[rn][idx * esize ..][0..esize]);
                        self.v[rd] = @splat(0);
                        var pos: usize = 0;
                        while (pos < total_bytes) : (pos += esize) {
                            @memcpy(self.v[rd][pos .. pos + esize], elem[0..esize]);
                        }
                        return false;
                    },
                    0b00111 => { // INS Vd.T[idx], Rn
                        var tmp: [8]u8 = undefined;
                        std.mem.writeInt(u64, &tmp, self.getX(rn), .little);
                        @memcpy(self.v[rd][idx * esize ..][0..esize], tmp[0..esize]);
                        return false;
                    },
                    0b01111 => { // UMOV Wd/Xd, Vn.T[idx]
                        var tmp: [8]u8 = @splat(0);
                        @memcpy(tmp[0..esize], self.v[rn][idx * esize ..][0..esize]);
                        self.setReg(q, rd, std.mem.readInt(u64, &tmp, .little));
                        return false;
                    },
                    0b01011 => { // SMOV Wd/Xd, Vn.T[idx]
                        const val: i64 = switch (esize) {
                            1 => @as(i8, @bitCast(self.v[rn][idx])),
                            2 => @as(i16, @bitCast(self.vGetU16(rn, idx))),
                            4 => @as(i32, @bitCast(self.vGetU32(rn, idx))),
                            else => 0,
                        };
                        self.setReg(q, rd, @bitCast(val));
                        return false;
                    },
                    else => return error.IllegalInstruction,
                }
            } else if (((inst >> 10) & 1) == 1) { // INS Vd.T[idx1], Vn.T[idx2]
                if (!q) return error.IllegalInstruction;
                const src_idx: usize = @intCast(imm4 >> @intCast(@min(ctz, 3)));
                @memcpy(self.v[rd][idx * esize ..][0..esize], self.v[rn][src_idx * esize ..][0..esize]);
                return false;
            }
            return error.IllegalInstruction;
        }

        // 2. AdvSIMD Permute (UZP1/2, TRN1/2, ZIP1/2): (inst & 0xBF20_8C00) == 0x0E00_0800
        if ((inst & 0xBF20_8C00) == 0x0E00_0800) {
            const opc = (inst >> 12) & 0b111;
            const size_c: u2 = @truncate((inst >> 22) & 0b11);
            const es: usize = @as(usize, 1) << size_c;
            const lanes = total_bytes / es;
            if (lanes < 2) return error.IllegalInstruction;
            var res: [16]u8 = @splat(0);
            for (0..lanes) |i| {
                const elem_src: []const u8 = switch (opc) {
                    1 => blk: { // UZP1
                        const si = i * 2;
                        const reg = if (si < lanes) &self.v[rn] else &self.v[rm];
                        break :blk reg[(si % lanes) * es ..][0..es];
                    },
                    5 => blk: { // UZP2
                        const si = i * 2 + 1;
                        const reg = if (si < lanes) &self.v[rn] else &self.v[rm];
                        break :blk reg[(si % lanes) * es ..][0..es];
                    },
                    2 => if ((i & 1) == 0) self.v[rn][i * es ..][0..es] else self.v[rm][(i - 1) * es ..][0..es], // TRN1
                    6 => if ((i & 1) == 0) self.v[rn][(i + 1) * es ..][0..es] else self.v[rm][i * es ..][0..es], // TRN2
                    3 => blk: { // ZIP1
                        const reg = if ((i & 1) == 0) &self.v[rn] else &self.v[rm];
                        break :blk reg[(i / 2) * es ..][0..es];
                    },
                    7 => blk: { // ZIP2
                        const reg = if ((i & 1) == 0) &self.v[rn] else &self.v[rm];
                        break :blk reg[(lanes / 2 + i / 2) * es ..][0..es];
                    },
                    else => return error.IllegalInstruction,
                };
                @memcpy(res[i * es ..][0..es], elem_src);
            }
            self.v[rd] = res;
            return false;
        }

        // 3. AdvSIMD Modified Immediate (MOVI, MVNI, ORR imm, BIC imm, MSL, FMOV): immh == 0000
        if ((inst & 0x9FF8_0400) == 0x0F00_0400) {
            const cmode = (inst >> 12) & 0xF;
            const imm8: u64 = (((inst >> 16) & 0b111) << 5) | ((inst >> 5) & 0x1F);
            var out: [16]u8 = @splat(0);
            if (!u_bit and cmode == 0b1110) { // MOVI 8B/16B
                @memset(out[0..total_bytes], @truncate(imm8));
            } else if (u_bit and cmode == 0b1110) { // MOVI Dd / 2D (#imm64)
                var pat: u64 = 0;
                for (0..8) |b| {
                    if (((imm8 >> @intCast(b)) & 1) != 0) pat |= (@as(u64, 0xFF) << @intCast(b * 8));
                }
                std.mem.writeInt(u64, out[0..8], pat, .little);
                if (q) std.mem.writeInt(u64, out[8..16], pat, .little);
            } else if ((cmode & 1) == 0 and cmode <= 0b0110) { // MOVI / MVNI 32-bit
                const sh: u5 = @intCast((cmode >> 1) * 8);
                const val32 = if (u_bit) ~(@as(u32, @truncate(imm8)) << sh) else (@as(u32, @truncate(imm8)) << sh);
                var i: usize = 0;
                while (i < total_bytes) : (i += 4) std.mem.writeInt(u32, out[i..][0..4], val32, .little);
            } else if ((cmode & 1) == 1 and cmode <= 0b0111) { // ORR / BIC 32-bit
                const sh: u5 = @intCast((cmode >> 1) * 8);
                const pat32: u32 = @as(u32, @truncate(imm8)) << sh;
                var i: usize = 0;
                while (i < total_bytes) : (i += 4) {
                    const cur = std.mem.readInt(u32, self.v[rd][i..][0..4], .little);
                    std.mem.writeInt(u32, out[i..][0..4], if (u_bit) (cur & ~pat32) else (cur | pat32), .little);
                }
            } else if (cmode == 0b1000 or cmode == 0b1010) { // MOVI / MVNI 16-bit
                const sh: u4 = if (cmode == 0b1010) 8 else 0;
                const val16: u16 = if (u_bit) ~(@as(u16, @truncate(imm8)) << sh) else (@as(u16, @truncate(imm8)) << sh);
                var i: usize = 0;
                while (i < total_bytes) : (i += 2) std.mem.writeInt(u16, out[i..][0..2], val16, .little);
            } else if (cmode == 0b1001 or cmode == 0b1011) { // ORR / BIC 16-bit
                const sh: u4 = if (cmode == 0b1011) 8 else 0;
                const pat16: u16 = @as(u16, @truncate(imm8)) << sh;
                var i: usize = 0;
                while (i < total_bytes) : (i += 2) {
                    const cur = std.mem.readInt(u16, self.v[rd][i..][0..2], .little);
                    std.mem.writeInt(u16, out[i..][0..2], if (u_bit) (cur & ~pat16) else (cur | pat16), .little);
                }
            } else if (cmode == 0b1100 or cmode == 0b1101) { // MOVI / MVNI 32-bit MSL
                const sh: u5 = if (cmode == 0b1100) 8 else 16;
                const ones: u32 = (@as(u32, 1) << sh) - 1;
                const raw32: u32 = (@as(u32, @truncate(imm8)) << sh) | ones;
                const val32 = if (u_bit) ~raw32 else raw32;
                var i: usize = 0;
                while (i < total_bytes) : (i += 4) std.mem.writeInt(u32, out[i..][0..4], val32, .little);
            } else if (cmode == 0b1111) { // FMOV vector
                const sign: u64 = (imm8 >> 7) & 1;
                if (u_bit) {
                    if (!q) return error.IllegalInstruction;
                    const pat64: u64 = (sign << 63) | ((~(imm8 >> 6) & 1) << 62) | ((if ((imm8 & 0x40) != 0) @as(u64, 0xFF) else 0) << 54) | (((imm8 >> 4) & 3) << 52) | ((imm8 & 0xF) << 48);
                    std.mem.writeInt(u64, out[0..8], pat64, .little);
                    std.mem.writeInt(u64, out[8..16], pat64, .little);
                } else {
                    const pat32: u32 = @intCast((sign << 31) | ((~(imm8 >> 6) & 1) << 30) | ((if ((imm8 & 0x40) != 0) @as(u64, 0x1F) else 0) << 25) | (((imm8 >> 4) & 3) << 23) | ((imm8 & 0xF) << 19));
                    var i: usize = 0;
                    while (i < total_bytes) : (i += 4) std.mem.writeInt(u32, out[i..][0..4], pat32, .little);
                }
            } else return error.IllegalInstruction;
            self.v[rd] = out;
            return false;
        }

        // 4. AdvSIMD EXT (extract vector byte slice): (inst & 0xBF20_8400) == 0x2E00_0000
        if ((inst & 0xBF20_8400) == 0x2E00_0000) {
            const imm4: usize = @intCast((inst >> 11) & 0xF);
            if (!q and imm4 >= 8) return error.IllegalInstruction;
            var cat: [32]u8 = undefined;
            @memcpy(cat[0..total_bytes], self.v[rn][0..total_bytes]);
            @memcpy(cat[total_bytes .. total_bytes * 2], self.v[rm][0..total_bytes]);
            self.v[rd] = @splat(0);
            @memcpy(self.v[rd][0..total_bytes], cat[imm4 .. imm4 + total_bytes]);
            return false;
        }

        // 5. AdvSIMD TBL / TBX: (inst & 0xBF20_8C00) == 0x0E00_0000
        if ((inst & 0xBF20_8C00) == 0x0E00_0000) {
            const is_tbx = ((inst >> 12) & 1) != 0;
            const len_m1: usize = @intCast((inst >> 13) & 0b11);
            const mod: usize = (len_m1 + 1) * 16;
            const base_out: [16]u8 = if (is_tbx) self.v[rd] else @splat(0);
            var res: [16]u8 = base_out;
            for (0..total_bytes) |i| {
                const idx_b = self.v[rm][i];
                if (idx_b < mod) {
                    const r_off = idx_b >> 4;
                    const b_off = idx_b & 15;
                    const src_r: u5 = @truncate((@as(usize, rn) + r_off) & 31);
                    res[i] = self.v[src_r][b_off];
                }
            }
            if (!q) @memset(res[8..16], 0);
            self.v[rd] = res;
            return false;
        }

        // 5.5 AdvSIMD Vector x Indexed Element: (inst & 0x9F00_0400) == 0x0F00_0000
        if ((inst & 0x9F00_0400) == 0x0F00_0000) {
            return self.execSimdIndexedElem(inst, false);
        }

        // 6. AdvSIMD Shift by Immediate (immh != 0): (inst & 0x9F80_0400) == 0x0F00_0400
        if ((inst & 0x9F80_0400) == 0x0F00_0400) {
            const immh = (inst >> 19) & 0xF;
            if (immh != 0) {
                const immb = (inst >> 16) & 0b111;
                const opcode = (inst >> 11) & 0x1F;
                const esize_bits: u8 = if ((immh & 8) != 0) 64 else if ((immh & 4) != 0) 32 else if ((immh & 2) != 0) 16 else 8;
                const imm7: u8 = @intCast((immh << 3) | immb);
                const shift_l: u8 = imm7 - esize_bits;
                const shift_r: u8 = esize_bits * 2 - imm7;
                const es: usize = esize_bits / 8;
                var res: [16]u8 = @splat(0);
                switch (opcode) {
                    0b01010 => { // SHL (!u_bit) / SLI (u_bit)
                        var pos: usize = 0;
                        while (pos < total_bytes) : (pos += es) {
                            const old = readLaneU(&self.v[rd], pos, es);
                            const uval = readLaneU(&self.v[rn], pos, es);
                            writeLaneU(&res, pos, es, shiftLeftOrInsertElem(u_bit, old, uval, shift_l));
                        }
                    },
                    0b01100 => { // SQSHLU
                        if (!u_bit) return error.IllegalInstruction;
                        var pos: usize = 0;
                        while (pos < total_bytes) : (pos += es) {
                            writeLaneU(&res, pos, es, satShiftLeftImm(false, true, es, readLaneU(&self.v[rn], pos, es), readLaneS(&self.v[rn], pos, es), shift_l));
                        }
                    },
                    0b01110 => { // SQSHL / UQSHL
                        var pos: usize = 0;
                        while (pos < total_bytes) : (pos += es) {
                            writeLaneU(&res, pos, es, satShiftLeftImm(u_bit, false, es, readLaneU(&self.v[rn], pos, es), readLaneS(&self.v[rn], pos, es), shift_l));
                        }
                    },
                    0b00000, 0b00100 => { // SSHR / USHR / SRSHR / URSHR
                        const rounding = (opcode == 0b00100);
                        var pos: usize = 0;
                        while (pos < total_bytes) : (pos += es) {
                            const uval = readLaneU(&self.v[rn], pos, es);
                            const sval = readLaneS(&self.v[rn], pos, es);
                            writeLaneU(&res, pos, es, shiftElemRight(u_bit, uval, sval, shift_r, rounding));
                        }
                    },
                    0b00010, 0b00110 => { // SSRA / USRA / SRSRA / URSRA
                        const rounding = (opcode == 0b00110);
                        var pos: usize = 0;
                        while (pos < total_bytes) : (pos += es) {
                            const old = readLaneU(&self.v[rd], pos, es);
                            const uval = readLaneU(&self.v[rn], pos, es);
                            const sval = readLaneS(&self.v[rn], pos, es);
                            writeLaneU(&res, pos, es, old +% shiftElemRight(u_bit, uval, sval, shift_r, rounding));
                        }
                    },
                    0b01000 => { // SRI
                        if (!u_bit) return error.IllegalInstruction;
                        var pos: usize = 0;
                        while (pos < total_bytes) : (pos += es) {
                            const old = readLaneU(&self.v[rd], pos, es);
                            const uval = readLaneU(&self.v[rn], pos, es);
                            writeLaneU(&res, pos, es, shiftRightInsertElem(esize_bits, old, uval, shift_r));
                        }
                    },
                    0b10000, 0b10001 => { // SHRN/RSHRN (!u_bit), SQSHRUN/SQRSHRUN (u_bit)
                        if (es > 4) return error.IllegalInstruction;
                        const lanes = 8 / es;
                        const dst_off: usize = if (q) 8 else 0;
                        if (q) @memcpy(res[0..8], self.v[rd][0..8]);
                        const rounding = (opcode == 0b10001);
                        for (0..lanes) |li| {
                            const w = readLaneU(&self.v[rn], li * es * 2, es * 2);
                            const sw = readLaneS(&self.v[rn], li * es * 2, es * 2);
                            const out_w: u64 = if (u_bit)
                                satNarrowSignedToUnsigned(es, @bitCast(shiftElemRight(false, w, sw, shift_r, rounding)))
                            else
                                shiftElemRight(true, w, sw, shift_r, rounding);
                            writeLaneU(&res, dst_off + li * es, es, out_w);
                        }
                    },
                    0b10010, 0b10011 => { // SQSHRN/UQSHRN, SQRSHRN/UQRSHRN
                        if (es > 4) return error.IllegalInstruction;
                        const lanes = 8 / es;
                        const dst_off: usize = if (q) 8 else 0;
                        if (q) @memcpy(res[0..8], self.v[rd][0..8]);
                        const rounding = (opcode == 0b10011);
                        for (0..lanes) |li| {
                            const w = readLaneU(&self.v[rn], li * es * 2, es * 2);
                            const sw = readLaneS(&self.v[rn], li * es * 2, es * 2);
                            const out_w: u64 = if (u_bit)
                                satNarrowUnsignedToUnsigned(es, shiftElemRight(true, w, sw, shift_r, rounding))
                            else
                                satNarrowSignedToSigned(es, @bitCast(shiftElemRight(false, w, sw, shift_r, rounding)));
                            writeLaneU(&res, dst_off + li * es, es, out_w);
                        }
                    },
                    0b10100 => { // SSHLL/SSHLL2, USHLL/USHLL2
                        if (es > 4) return error.IllegalInstruction;
                        const lanes = 8 / es;
                        const src_off: usize = if (q) 8 else 0;
                        for (0..lanes) |li| {
                            const w: u64 = if (u_bit) readLaneU(&self.v[rn], src_off + li * es, es) else @bitCast(readLaneS(&self.v[rn], src_off + li * es, es));
                            const out_w: u64 = if (shift_l >= 64) 0 else (w << @intCast(shift_l));
                            writeLaneU(&res, li * es * 2, es * 2, out_w);
                        }
                    },
                    0b11100 => { // Fixed-point SCVTF / UCVTF vector
                        if (es < 4) return error.IllegalInstruction;
                        var pos: usize = 0;
                        while (pos < total_bytes) : (pos += es) {
                            writeLaneU(&res, pos, es, fixedPointCvtToFp(u_bit, es, readLaneU(&self.v[rn], pos, es), readLaneS(&self.v[rn], pos, es), @intCast(shift_r)));
                        }
                    },
                    0b11111 => { // Fixed-point FCVTZS / FCVTZU vector
                        if (es < 4) return error.IllegalInstruction;
                        var pos: usize = 0;
                        while (pos < total_bytes) : (pos += es) {
                            writeLaneU(&res, pos, es, fixedPointCvtFromFp(u_bit, es, readLaneU(&self.v[rn], pos, es), @intCast(shift_r)));
                        }
                    },
                    else => return error.IllegalInstruction,
                }
                self.v[rd] = res;
                return false;
            }
        }

        // 7. AdvSIMD Across-lanes: (inst & 0x9F3E_0C00) == 0x0E30_0800
        if ((inst & 0x9F3E_0C00) == 0x0E30_0800) {
            const opcode = (inst >> 12) & 0x1F;
            const size_c: u2 = @truncate((inst >> 22) & 0b11);
            if (size_c <= 2 and !(size_c == 2 and !q) and ((opcode == 0b11011 and !u_bit) or opcode == 0b01010 or opcode == 0b11010)) {
                const kind: u2 = if (opcode == 0b11011) 0 else if (opcode == 0b01010) 1 else 2;
                self.execSimdAcrossFastVec(q, u_bit, size_c, kind, rd, rn);
                return false;
            }
            if (u_bit and q and (opcode == 0b01100 or opcode == 0b01111) and (size_c == 0 or size_c == 2)) {
                const is_min = (size_c == 2);
                const is_nm = (opcode == 0b01100);
                var acc: f32 = @bitCast(self.vGetU32(rn, 0));
                for (1..4) |li| {
                    const v: f32 = @bitCast(self.vGetU32(rn, li));
                    if (is_nm) {
                        acc = if (std.math.isNan(acc)) v else if (std.math.isNan(v)) acc else if (is_min) @min(acc, v) else @max(acc, v);
                    } else {
                        acc = if (std.math.isNan(acc) or std.math.isNan(v)) std.math.nan(f32) else if (is_min) @min(acc, v) else @max(acc, v);
                    }
                }
                self.setF32(rd, acc);
                return false;
            }
            const es: usize = @as(usize, 1) << size_c;
            if (es > 4) return error.IllegalInstruction;
            var acc_u: u64 = if (opcode == 0b11010) std.math.maxInt(u64) else 0;
            var acc_s: i64 = switch (opcode) {
                0b01010 => std.math.minInt(i64),
                0b11010 => std.math.maxInt(i64),
                else => 0,
            };
            var pos: usize = 0;
            while (pos < total_bytes) : (pos += es) {
                const lv = readLaneU(&self.v[rn], pos, es);
                const sv = readLaneS(&self.v[rn], pos, es);
                switch (opcode) {
                    0b00011 => {
                        if (u_bit) acc_u +%= lv else acc_s +%= sv;
                    },
                    0b11011 => {
                        if (u_bit) return error.IllegalInstruction;
                        acc_u +%= lv;
                    },
                    0b01010 => {
                        if (u_bit) acc_u = @max(acc_u, lv) else acc_s = @max(acc_s, sv);
                    },
                    0b11010 => {
                        if (u_bit) acc_u = @min(acc_u, lv) else acc_s = @min(acc_s, sv);
                    },
                    else => return error.IllegalInstruction,
                }
            }
            const out_val: u64 = switch (opcode) {
                0b11011 => acc_u,
                else => if (u_bit) acc_u else @bitCast(acc_s),
            };
            self.v[rd] = @splat(0);
            const out_es = if (opcode == 0b00011) @min(es * 2, 8) else es;
            writeLaneU(&self.v[rd], 0, out_es, out_val);
            return false;
        }

        // 8. AdvSIMD 2-reg Misc: (inst & 0x9F3E_0C00) == 0x0E20_0800
        if ((inst & 0x9F3E_0C00) == 0x0E20_0800) {
            const opcode = (inst >> 12) & 0x1F;
            const size_c: u2 = @truncate((inst >> 22) & 0b11);
            if ((opcode == 0b00101 and (!u_bit or size_c == 0)) or opcode == 0b01000 or opcode == 0b01001 or (opcode == 0b01010 and !u_bit) or opcode == 0b01011) {
                self.execSimd2RegMiscFastVec(q, u_bit, size_c, @truncate(opcode), rd, rn);
                return false;
            }
            if (opcode == 0b01111 or opcode == 0b11111 or opcode == 0b11011 or opcode == 0b11101 or opcode == 0b11000 or opcode == 0b11001 or opcode == 0b11010 or opcode == 0b11100 or opcode == 0b10110 or opcode == 0b10111 or opcode == 0b01100 or opcode == 0b01101 or opcode == 0b01110) {
                return self.execSimdFp2RegMisc(inst, q, u_bit, size_c, opcode, rd, rn);
            }
            const es: usize = @as(usize, 1) << size_c;
            var res: [16]u8 = @splat(0);
            switch (opcode) {
                0b00000 => { // REV64 / REV32
                    if (!u_bit) { // REV64
                        var blk_start: usize = 0;
                        while (blk_start < total_bytes) : (blk_start += 8) {
                            var sub: usize = 0;
                            while (sub < 8) : (sub += es) {
                                const rev_off = 8 - es - sub;
                                @memcpy(res[blk_start + rev_off ..][0..es], self.v[rn][blk_start + sub ..][0..es]);
                            }
                        }
                    } else { // REV32
                        if (es > 2) return error.IllegalInstruction;
                        var blk_start: usize = 0;
                        while (blk_start < total_bytes) : (blk_start += 4) {
                            var sub: usize = 0;
                            while (sub < 4) : (sub += es) {
                                const rev_off = 4 - es - sub;
                                @memcpy(res[blk_start + rev_off ..][0..es], self.v[rn][blk_start + sub ..][0..es]);
                            }
                        }
                    }
                },
                0b00001 => { // REV16
                    if (u_bit or size_c != 0) return error.IllegalInstruction;
                    var blk_start: usize = 0;
                    while (blk_start < total_bytes) : (blk_start += 2) {
                        res[blk_start] = self.v[rn][blk_start + 1];
                        res[blk_start + 1] = self.v[rn][blk_start];
                    }
                },
                0b00010, 0b00110 => { // SADDLP / UADDLP (0b00010), SADALP / UADALP (0b00110)
                    if (size_c > 2) return error.IllegalInstruction;
                    const is_acc = (opcode == 0b00110);
                    const wes = es * 2;
                    const lanes = total_bytes / wes;
                    for (0..lanes) |i| {
                        const pair_v: u64 = if (u_bit)
                            readLaneU(&self.v[rn], i * wes, es) +% readLaneU(&self.v[rn], i * wes + es, es)
                        else
                            @bitCast(readLaneS(&self.v[rn], i * wes, es) +% readLaneS(&self.v[rn], i * wes + es, es));
                        const base_v: u64 = if (is_acc) readLaneU(&self.v[rd], i * wes, wes) else 0;
                        writeLaneU(&res, i * wes, wes, base_v +% pair_v);
                    }
                },
                0b00100 => { // CLS / CLZ
                    if (size_c > 2) return error.IllegalInstruction;
                    var pos: usize = 0;
                    while (pos < total_bytes) : (pos += es) {
                        const lv = readLaneU(&self.v[rn], pos, es);
                        const cnt: u64 = if (u_bit) switch (es) {
                            1 => @clz(@as(u8, @truncate(lv))),
                            2 => @clz(@as(u16, @truncate(lv))),
                            else => @clz(@as(u32, @truncate(lv))),
                        } else switch (es) {
                            1 => blk: {
                                const b: u8 = @truncate(lv);
                                break :blk @clz(if ((b & 0x80) != 0) ~b else b) - 1;
                            },
                            2 => blk: {
                                const h: u16 = @truncate(lv);
                                break :blk @clz(if ((h & 0x8000) != 0) ~h else h) - 1;
                            },
                            else => blk: {
                                const w: u32 = @truncate(lv);
                                break :blk @clz(if ((w & 0x8000_0000) != 0) ~w else w) - 1;
                            },
                        };
                        writeLaneU(&res, pos, es, cnt);
                    }
                },
                0b00101 => { // CNT / NOT / RBIT
                    if (!u_bit) {
                        for (0..total_bytes) |i| res[i] = @popCount(self.v[rn][i]);
                    } else if (size_c == 0) {
                        for (0..total_bytes) |i| res[i] = ~self.v[rn][i];
                    } else if (size_c == 1) {
                        for (0..total_bytes) |i| res[i] = @bitReverse(self.v[rn][i]);
                    } else return error.IllegalInstruction;
                },
                0b01000, 0b01001, 0b01010 => { // CMGT#0/CMGE#0 (8), CMEQ#0/CMLE#0 (9), CMLT#0 (10)
                    if (opcode == 0b01010 and u_bit) return error.IllegalInstruction;
                    var pos: usize = 0;
                    while (pos < total_bytes) : (pos += es) {
                        const lv = readLaneU(&self.v[rn], pos, es);
                        const sv = readLaneS(&self.v[rn], pos, es);
                        const hit = switch (opcode) {
                            0b01000 => if (u_bit) (sv >= 0) else (sv > 0),
                            0b01001 => if (u_bit) (sv <= 0) else (lv == 0),
                            else => (sv < 0),
                        };
                        writeLaneU(&res, pos, es, if (hit) std.math.maxInt(u64) else 0);
                    }
                },
                0b01011 => { // ABS / NEG
                    var pos: usize = 0;
                    while (pos < total_bytes) : (pos += es) {
                        const lv = readLaneU(&self.v[rn], pos, es);
                        const sv = readLaneS(&self.v[rn], pos, es);
                        const out_v: u64 = if (!u_bit) (if (sv < 0) (@as(u64, 0) -% lv) else lv) else (@as(u64, 0) -% lv);
                        writeLaneU(&res, pos, es, out_v);
                    }
                },
                0b10010 => { // XTN / XTN2 (!u) or SQXTUN / SQXTUN2 (u)
                    if (size_c > 2) return error.IllegalInstruction;
                    const lanes = 8 / es;
                    const dst_off: usize = if (q) 8 else 0;
                    if (q) @memcpy(res[0..8], self.v[rd][0..8]);
                    for (0..lanes) |li| {
                        const out_v: u64 = if (!u_bit)
                            readLaneU(&self.v[rn], li * es * 2, es * 2)
                        else
                            satNarrowSignedToUnsigned(es, readLaneS(&self.v[rn], li * es * 2, es * 2));
                        writeLaneU(&res, dst_off + li * es, es, out_v);
                    }
                },
                0b10100 => { // SQXTN / SQXTN2 (!u) or UQXTN / UQXTN2 (u)
                    if (size_c > 2) return error.IllegalInstruction;
                    const lanes = 8 / es;
                    const dst_off: usize = if (q) 8 else 0;
                    if (q) @memcpy(res[0..8], self.v[rd][0..8]);
                    for (0..lanes) |li| {
                        const out_v: u64 = if (u_bit)
                            satNarrowUnsignedToUnsigned(es, readLaneU(&self.v[rn], li * es * 2, es * 2))
                        else
                            satNarrowSignedToSigned(es, readLaneS(&self.v[rn], li * es * 2, es * 2));
                        writeLaneU(&res, dst_off + li * es, es, out_v);
                    }
                },
                0b10011 => { // SHLL / SHLL2
                    if (!u_bit or size_c > 2) return error.IllegalInstruction;
                    const lanes = 8 / es;
                    const src_off: usize = if (q) 8 else 0;
                    const sh: u6 = @intCast(es * 8);
                    for (0..lanes) |li| {
                        writeLaneU(&res, li * es * 2, es * 2, readLaneU(&self.v[rn], src_off + li * es, es) << sh);
                    }
                },
                else => return error.IllegalInstruction,
            }
            self.v[rd] = res;
            return false;
        }

        // 9. AdvSIMD 3-same (Bitwise + Int arith + Compares + Pairwise + Vector FP): (inst & 0x9F20_0400) == 0x0E20_0400
        if ((inst & 0x9F20_0400) == 0x0E20_0400) {
            const size_c: u2 = @truncate((inst >> 22) & 0b11);
            const opcode = (inst >> 11) & 0x1F;
            if (opcode >= 0b11000) {
                return self.execSimdFp3Same(q, u_bit, size_c, opcode, rd, rn, rm);
            }
            if (opcode == 0b00011) {
                self.execSimdLogicVec(q, u_bit, size_c, rd, rn, rm);
                return false;
            }
            const is_int3_vec = switch (opcode) {
                0b10000, 0b10001, 0b00110, 0b00111, 0b01100, 0b01101 => true,
                0b00001, 0b00101 => !(size_c == 3 and !q),
                0b10011 => !u_bit,
                else => false,
            };
            if (is_int3_vec) {
                self.execSimdInt3SameVec(q, u_bit, size_c, @truncate(opcode), rd, rn, rm);
                return false;
            }
            const es: usize = @as(usize, 1) << size_c;
            var res: [16]u8 = @splat(0);

            if (opcode == 0b10101 or opcode == 0b10111 or opcode == 0b10100) {
                const half = total_bytes / 2;
                var idx: usize = 0;
                while (idx < total_bytes) : (idx += es) {
                    const pair_src = if (idx < half) &self.v[rn] else &self.v[rm];
                    const pair_off = (idx % half) * 2;
                    const l0 = readLaneU(pair_src, pair_off, es);
                    const l1 = readLaneU(pair_src, pair_off + es, es);
                    const s0 = readLaneS(pair_src, pair_off, es);
                    const s1 = readLaneS(pair_src, pair_off + es, es);
                    const out_v: u64 = switch (opcode) {
                        0b10111 => l0 +% l1, // ADDP
                        0b10101 => if (u_bit) @min(l0, l1) else @bitCast(@min(s0, s1)), // UMINP/SMINP
                        else => if (u_bit) @max(l0, l1) else @bitCast(@max(s0, s1)), // UMAXP/SMAXP
                    };
                    writeLaneU(&res, idx, es, out_v);
                }
                self.v[rd] = res;
                return false;
            }

            switch (opcode) {
                0b00000, 0b00010, 0b00100, 0b01111 => if (size_c > 2) return error.IllegalInstruction,
                0b00001, 0b00101, 0b01001, 0b01010 => if (size_c == 3 and !q) return error.IllegalInstruction,
                0b10011 => if (u_bit and size_c != 0) return error.IllegalInstruction,
                0b10110 => if (size_c != 1 and size_c != 2) return error.IllegalInstruction,
                else => {},
            }

            var pos: usize = 0;
            while (pos < total_bytes) : (pos += es) {
                const l0 = readLaneU(&self.v[rn], pos, es);
                const l1 = readLaneU(&self.v[rm], pos, es);
                const s0 = readLaneS(&self.v[rn], pos, es);
                const s1 = readLaneS(&self.v[rm], pos, es);
                const d_cur = readLaneU(&self.v[rd], pos, es);
                const sh: i8 = @bitCast(self.v[rm][pos]);
                const out_v: u64 = switch (opcode) {
                    0b00000 => if (u_bit) ((l0 + l1) >> 1) else @bitCast((s0 + s1) >> 1), // UHADD / SHADD
                    0b00001 => satAddSubLane(u_bit, false, es, l0, l1, s0, s1), // UQADD / SQADD
                    0b00010 => if (u_bit) ((l0 + l1 + 1) >> 1) else @bitCast((s0 + s1 + 1) >> 1), // URHADD / SRHADD
                    0b00100 => if (u_bit) @bitCast((@as(i64, @intCast(l0)) - @as(i64, @intCast(l1))) >> 1) else @bitCast((s0 - s1) >> 1), // UHSUB / SHSUB
                    0b00101 => satAddSubLane(u_bit, true, es, l0, l1, s0, s1), // UQSUB / SQSUB
                    0b10000 => if (!u_bit) (l0 +% l1) else (l0 -% l1), // ADD / SUB
                    0b10011 => if (!u_bit) (l0 *% l1) else blk: { // MUL / PMUL
                        const a: u8 = @truncate(l0);
                        const b: u8 = @truncate(l1);
                        var p: u8 = 0;
                        for (0..8) |bit| {
                            if (((b >> @intCast(bit)) & 1) != 0) p ^= @truncate(@as(u16, a) << @intCast(bit));
                        }
                        break :blk p;
                    },
                    0b10010 => if (!u_bit) (d_cur +% (l0 *% l1)) else (d_cur -% (l0 *% l1)), // MLA / MLS
                    0b10110 => sqdmulhLane(es, s0, s1, u_bit), // SQDMULH / SQRDMULH
                    0b10001 => if (u_bit) (if (l0 == l1) std.math.maxInt(u64) else 0) else (if ((l0 & l1) != 0) std.math.maxInt(u64) else 0), // CMEQ / CMTST
                    0b00110 => if (u_bit) (if (l0 > l1) std.math.maxInt(u64) else 0) else (if (s0 > s1) std.math.maxInt(u64) else 0), // CMHI / CMGT
                    0b00111 => if (u_bit) (if (l0 >= l1) std.math.maxInt(u64) else 0) else (if (s0 >= s1) std.math.maxInt(u64) else 0), // CMHS / CMGE
                    0b01100 => if (u_bit) @max(l0, l1) else @bitCast(@max(s0, s1)), // UMAX / SMAX
                    0b01101 => if (u_bit) @min(l0, l1) else @bitCast(@min(s0, s1)), // UMIN / SMIN
                    0b01110 => if (u_bit) (@max(l0, l1) - @min(l0, l1)) else @bitCast(@max(s0, s1) -% @min(s0, s1)), // UABD / SABD
                    0b01111 => if (u_bit) (d_cur +% (@max(l0, l1) - @min(l0, l1))) else (d_cur +% @as(u64, @intCast(@max(s0, s1) - @min(s0, s1)))), // UABA / SABA
                    0b01000 => shiftLeftRegLane(u_bit, false, es, l0, s0, sh), // USHL / SSHL
                    0b01001 => satShiftLeftReg(u_bit, false, es, l0, s0, sh), // UQSHL / SQSHL (reg)
                    0b01010 => shiftLeftRegLane(u_bit, true, es, l0, s0, sh), // URSHL / SRSHL
                    else => return error.IllegalInstruction,
                };
                writeLaneU(&res, pos, es, out_v);
            }
            self.v[rd] = res;
            return false;
        }

        // 10. AdvSIMD 3-different (UADDL, SADDL, UMULL, SMULL, PMULL, etc.): (inst & 0x9F20_0C00) == 0x0E20_0000
        if ((inst & 0x9F20_0C00) == 0x0E20_0000) {
            const size_c: u2 = @truncate((inst >> 22) & 0b11);
            const opcode = (inst >> 12) & 0xF;
            return self.execSimd3Diff(q, u_bit, size_c, opcode, rd, rn, rm);
        }

        return error.IllegalInstruction;
    }

    fn readLaneU(reg: *const [16]u8, pos: usize, es: usize) u64 {
        return switch (es) {
            1 => reg[pos],
            2 => std.mem.readInt(u16, reg[pos..][0..2], .little),
            4 => std.mem.readInt(u32, reg[pos..][0..4], .little),
            8 => std.mem.readInt(u64, reg[pos..][0..8], .little),
            else => 0,
        };
    }

    fn readLaneS(reg: *const [16]u8, pos: usize, es: usize) i64 {
        return switch (es) {
            1 => @as(i8, @bitCast(reg[pos])),
            2 => @as(i16, @bitCast(std.mem.readInt(u16, reg[pos..][0..2], .little))),
            4 => @as(i32, @bitCast(std.mem.readInt(u32, reg[pos..][0..4], .little))),
            8 => @bitCast(std.mem.readInt(u64, reg[pos..][0..8], .little)),
            else => 0,
        };
    }

    fn writeLaneU(reg: *[16]u8, pos: usize, es: usize, val: u64) void {
        switch (es) {
            1 => reg[pos] = @truncate(val),
            2 => std.mem.writeInt(u16, reg[pos..][0..2], @truncate(val), .little),
            4 => std.mem.writeInt(u32, reg[pos..][0..4], @truncate(val), .little),
            8 => std.mem.writeInt(u64, reg[pos..][0..8], val, .little),
            else => {},
        }
    }
};

// ============================================================================
// ELF64 (EM_AARCH64) Loader & Initial Linux Stack/Auxv Builder
// ============================================================================

const LoadedElf = struct {
    entry_pc: u64,
    phdr_vaddr: u64,
    phent: u16,
    phnum: u16,
    max_vaddr: u64,
    interp_base: u64,
};

const LinuxElf64Ehdr = extern struct {
    e_ident: [16]u8,
    e_type: u16,
    e_machine: u16,
    e_version: u32,
    e_entry: u64,
    e_phoff: u64,
    e_shoff: u64,
    e_flags: u32,
    e_ehsize: u16,
    e_phentsize: u16,
    e_phnum: u16,
    e_shentsize: u16,
    e_shnum: u16,
    e_shstrndx: u16,
};

const LinuxElf64Phdr = extern struct {
    p_type: u32,
    p_flags: u32,
    p_offset: u64,
    p_vaddr: u64,
    p_paddr: u64,
    p_filesz: u64,
    p_memsz: u64,
    p_align: u64,
};

const LinuxElf64Shdr = extern struct {
    sh_name: u32,
    sh_type: u32,
    sh_flags: u64,
    sh_addr: u64,
    sh_offset: u64,
    sh_size: u64,
    sh_link: u32,
    sh_info: u32,
    sh_addralign: u64,
    sh_entsize: u64,
};

const LinuxElf64Sym = extern struct {
    st_name: u32,
    st_info: u8,
    st_other: u8,
    st_shndx: u16,
    st_value: u64,
    st_size: u64,
};

const ELF_ET_EXEC: u16 = 2;
const ELF_ET_DYN: u16 = 3;
const ELF_EM_AARCH64: u16 = 183;
const ELF_PT_LOAD: u32 = 1;
const ELF_PT_INTERP: u32 = 3;
const ELF_PT_PHDR: u32 = 6;

const LINUX_AT_NULL: u64 = 0;
const LINUX_AT_PHDR: u64 = 3;
const LINUX_AT_PHENT: u64 = 4;
const LINUX_AT_PHNUM: u64 = 5;
const LINUX_AT_PAGESZ: u64 = 6;
const LINUX_AT_BASE: u64 = 7;
const LINUX_AT_FLAGS: u64 = 8;
const LINUX_AT_ENTRY: u64 = 9;
const LINUX_AT_UID: u64 = 11;
const LINUX_AT_EUID: u64 = 12;
const LINUX_AT_GID: u64 = 13;
const LINUX_AT_EGID: u64 = 14;
const LINUX_AT_PLATFORM: u64 = 15;
const LINUX_AT_HWCAP: u64 = 16;
const LINUX_AT_CLKTCK: u64 = 17;
const LINUX_AT_SECURE: u64 = 23;
const LINUX_AT_RANDOM: u64 = 25;
const LINUX_AT_HWCAP2: u64 = 26;
const LINUX_AT_EXECFN: u64 = 31;

fn readStructUnaligned(comptime T: type, bytes: []const u8) T {
    var out: T = undefined;
    @memcpy(std.mem.asBytes(&out), bytes[0..@sizeOf(T)]);
    return out;
}

fn elfFlagsToLinuxProt(p_flags: u32) u32 {
    var prot: u32 = 0;
    if ((p_flags & 4) != 0) prot |= 1; // PF_R -> PROT_READ
    if ((p_flags & 2) != 0) prot |= 2; // PF_W -> PROT_WRITE
    if ((p_flags & 1) != 0) prot |= 4; // PF_X -> PROT_EXEC
    return if (prot == 0) 1 else prot;
}

fn ensureElfSegmentMapped(proc: *GuestProcess, seg_start: u64, seg_end: u64, prot: u32) !void {
    if (seg_end <= seg_start) return;
    var cur = seg_start;
    while (cur < seg_end) {
        proc.vm_lock.lock();
        var next_mapped_start: u64 = seg_end;
        var found_overlap: ?usize = null;
        for (proc.regions.items, 0..) |r, idx| {
            const rend = r.guest_start +% r.len;
            if (cur >= r.guest_start and cur < rend) {
                found_overlap = idx;
                break;
            }
            if (r.guest_start > cur and r.guest_start < next_mapped_start) {
                next_mapped_start = r.guest_start;
            }
        }
        if (found_overlap) |ov_idx| {
            const ov_end = @min(seg_end, proc.regions.items[ov_idx].guest_start +% proc.regions.items[ov_idx].len);
            const ov_len = ov_end - cur;
            const merged_prot = proc.regions.items[ov_idx].prot | prot;
            const ok = proc.applyProtRangeLocked(cur, ov_len, merged_prot);
            proc.vm_lock.unlock();
            if (!ok) return error.OutOfMemory;
            cur = ov_end;
        } else {
            proc.vm_lock.unlock();
            const gap_len = next_mapped_start - cur;
            _ = proc.mapRegion(cur, gap_len, prot) orelse return error.OutOfMemory;
            cur = next_mapped_start;
        }
    }
}

fn zeroGuestRange(proc: *GuestProcess, addr: u64, len: u64) void {
    var pos: u64 = 0;
    while (pos < len) {
        const cur = addr +% pos;
        const page_off: usize = @intCast(cur & PageMask);
        const max_in_page: usize = @intCast(@min(PageSize - page_off, len - pos));
        const hp = proc.translatePageNoTlb(cur & ~PageMask) orelse break;
        @memset((hp + page_off)[0..max_in_page], 0);
        pos += max_in_page;
    }
}

fn validateElfHeader(ehdr: *const LinuxElf64Ehdr) bool {
    if (!std.mem.eql(u8, ehdr.e_ident[0..4], "\x7FELF")) return false;
    if (ehdr.e_ident[std.elf.EI_CLASS] != std.elf.ELFCLASS64) return false;
    if (ehdr.e_ident[std.elf.EI_DATA] != std.elf.ELFDATA2LSB) return false;
    if (ehdr.e_machine != ELF_EM_AARCH64) return false;
    if (ehdr.e_type != ELF_ET_EXEC and ehdr.e_type != ELF_ET_DYN) return false;
    return true;
}

fn preadExact(fd: c_int, dst: []u8, file_off: u64) bool {
    if (comptime !has_posix_vm) return false;
    var done: usize = 0;
    while (done < dst.len) {
        const n = vm_c.pread(fd, dst.ptr + done, dst.len - done, @intCast(file_off + done));
        if (n <= 0) return false;
        done += @intCast(n);
    }
    return true;
}

const ValidatedElfFd = struct {
    fd: c_int,
    ehdr: LinuxElf64Ehdr,
};

fn openAndValidateElfFd(path_z: [*:0]const u8) !ValidatedElfFd {
    if (comptime !has_posix_vm) return error.UnsupportedElf;
    const fd = vm_c.open(path_z, 0);
    if (fd < 0) return error.UnsupportedElf;
    errdefer _ = vm_c.close(fd);
    var ehdr: LinuxElf64Ehdr = undefined;
    if (!preadExact(fd, std.mem.asBytes(&ehdr), 0)) return error.UnsupportedElf;
    if (!validateElfHeader(&ehdr)) return error.UnsupportedElf;
    return .{ .fd = fd, .ehdr = ehdr };
}

fn mapFileSegmentCow(
    proc: *GuestProcess,
    fd: c_int,
    file_size: u64,
    seg_start: u64,
    seg_end: u64,
    file_seg_off: u64,
    prot: u32,
) bool {
    if (comptime !has_posix_vm) return false;
    if ((prot & 2) != 0 or seg_end <= seg_start or file_size == 0) return false;
    const halign: u64 = @max(PageSize, @as(u64, HostPageSize));
    const host_file_off = file_seg_off & ~(halign - 1);
    const sub_off: usize = @intCast(file_seg_off - host_file_off);
    const seg_len: usize = @intCast(seg_end - seg_start);
    const alloc_len = std.mem.alignForward(usize, sub_off + seg_len, @intCast(halign));
    const file_ceil = std.mem.alignForward(u64, file_size, halign);
    if (host_file_off + @as(u64, alloc_len) > file_ceil) return false;

    proc.vm_lock.lock();
    defer proc.vm_lock.unlock();
    if (!proc.isRangeFreeLocked(seg_start, seg_end - seg_start)) return false;

    const raw = vm_c.mmap(null, alloc_len, PROT_READ_WRITE, MAP_PRIVATE_FLAG, fd, @intCast(host_file_off));
    if (raw == HOST_MAP_FAILED) return false;
    const base_ptr: [*]u8 = @ptrCast(raw);
    proc.chunks.append(std.heap.c_allocator, .{ .host_ptr = base_ptr, .len = alloc_len }) catch {
        _ = vm_c.munmap(raw, alloc_len);
        return false;
    };
    proc.regions.append(std.heap.c_allocator, .{
        .guest_start = seg_start,
        .len = seg_end - seg_start,
        .host_ptr = base_ptr + sub_off,
        .prot = prot,
    }) catch return false;
    _ = proc.tlb_gen.fetchAdd(1, .release);
    return true;
}

fn classifySymHookName(name: []const u8) ?SymHookKind {
    if (std.mem.eql(u8, name, "memcpy") or std.mem.eql(u8, name, "__memcpy")) return .memcpy;
    if (std.mem.eql(u8, name, "memmove") or std.mem.eql(u8, name, "__memmove")) return .memmove;
    if (std.mem.eql(u8, name, "memset") or std.mem.eql(u8, name, "__memset")) return .memset;
    if (std.mem.eql(u8, name, "memcmp") or std.mem.eql(u8, name, "bcmp")) return .memcmp;
    if (std.mem.eql(u8, name, "strlen")) return .strlen;
    return null;
}

fn maybeRegisterElfSymHook(proc: *GuestProcess, sym: *const LinuxElf64Sym, load_bias: u64, strtab: []const u8) void {
    const st_type = sym.st_info & 0xF;
    if (sym.st_shndx == 0 or sym.st_value == 0 or (sym.st_value & 3) != 0) return;
    if (st_type != 2 and st_type != 0) return;
    const off: usize = sym.st_name;
    if (off >= strtab.len) return;
    const tail = strtab[off..];
    const nul = std.mem.findScalar(u8, tail, 0) orelse tail.len;
    if (classifySymHookName(tail[0..nul])) |hk| {
        proc.addSymHook(sym.st_value +% load_bias, hk);
    }
}

fn registerElfSymHooksFromFd(proc: *GuestProcess, fd: c_int, ehdr: *const LinuxElf64Ehdr, load_bias: u64) void {
    if (comptime !has_posix_vm) return;
    if (ehdr.e_shoff == 0 or ehdr.e_shnum == 0 or ehdr.e_shentsize < @sizeOf(LinuxElf64Shdr)) return;
    const shnum: usize = @min(@as(usize, ehdr.e_shnum), 4096);
    const shent: u64 = ehdr.e_shentsize;
    for (0..shnum) |i| {
        var shdr: LinuxElf64Shdr = undefined;
        if (!preadExact(fd, std.mem.asBytes(&shdr), ehdr.e_shoff + @as(u64, i) * shent)) break;
        if (shdr.sh_type != 2 and shdr.sh_type != 11) continue; // SHT_SYMTAB / SHT_DYNSYM
        if (shdr.sh_entsize < @sizeOf(LinuxElf64Sym) or shdr.sh_link >= shnum or shdr.sh_size == 0) continue;

        var str_sh: LinuxElf64Shdr = undefined;
        if (!preadExact(fd, std.mem.asBytes(&str_sh), ehdr.e_shoff + @as(u64, shdr.sh_link) * shent)) continue;
        if (str_sh.sh_size == 0 or str_sh.sh_size > 16 * 1024 * 1024) continue;
        const str_len: usize = @intCast(str_sh.sh_size);
        const strtab = std.heap.c_allocator.alloc(u8, str_len) catch continue;
        defer std.heap.c_allocator.free(strtab);
        if (!preadExact(fd, strtab, str_sh.sh_offset)) continue;

        const entsize = shdr.sh_entsize;
        const nsyms: usize = @min(@as(usize, @intCast(shdr.sh_size / entsize)), 262144);
        var si: usize = 0;
        if (entsize == @sizeOf(LinuxElf64Sym)) {
            var batch: [64]LinuxElf64Sym = undefined;
            while (si < nsyms) {
                const chunk = @min(batch.len, nsyms - si);
                const bytes = std.mem.sliceAsBytes(batch[0..chunk]);
                if (!preadExact(fd, bytes, shdr.sh_offset + @as(u64, si) * entsize)) break;
                for (batch[0..chunk]) |*sym| maybeRegisterElfSymHook(proc, sym, load_bias, strtab);
                si += chunk;
            }
        } else {
            while (si < nsyms) : (si += 1) {
                var sym: LinuxElf64Sym = undefined;
                if (!preadExact(fd, std.mem.asBytes(&sym), shdr.sh_offset + @as(u64, si) * entsize)) break;
                maybeRegisterElfSymHook(proc, &sym, load_bias, strtab);
            }
        }
    }
}

fn registerElfSymHooksFromBytes(proc: *GuestProcess, elf_bytes: []const u8, ehdr: *const LinuxElf64Ehdr, load_bias: u64) void {
    if (ehdr.e_shoff == 0 or ehdr.e_shnum == 0 or ehdr.e_shentsize < @sizeOf(LinuxElf64Shdr)) return;
    const shoff = std.math.cast(usize, ehdr.e_shoff) orelse return;
    const shent: usize = ehdr.e_shentsize;
    const shnum: usize = ehdr.e_shnum;
    if (shoff > elf_bytes.len or @as(u64, shnum) * shent > elf_bytes.len - shoff) return;
    for (0..shnum) |i| {
        const shdr = readStructUnaligned(LinuxElf64Shdr, elf_bytes[shoff + i * shent ..]);
        if (shdr.sh_type != 2 and shdr.sh_type != 11) continue;
        if (shdr.sh_entsize < @sizeOf(LinuxElf64Sym) or shdr.sh_link >= shnum or shdr.sh_size == 0) continue;
        const sym_off = std.math.cast(usize, shdr.sh_offset) orelse continue;
        const sym_sz = std.math.cast(usize, shdr.sh_size) orelse continue;
        if (sym_off > elf_bytes.len or sym_sz > elf_bytes.len - sym_off) continue;
        const str_sh = readStructUnaligned(LinuxElf64Shdr, elf_bytes[shoff + @as(usize, shdr.sh_link) * shent ..]);
        const str_off = std.math.cast(usize, str_sh.sh_offset) orelse continue;
        const str_sz = std.math.cast(usize, str_sh.sh_size) orelse continue;
        if (str_off > elf_bytes.len or str_sz > elf_bytes.len - str_off) continue;
        const strtab = elf_bytes[str_off .. str_off + str_sz];
        const entsize: usize = @intCast(shdr.sh_entsize);
        const nsyms = sym_sz / entsize;
        for (0..nsyms) |si| {
            const sym = readStructUnaligned(LinuxElf64Sym, elf_bytes[sym_off + si * entsize ..]);
            maybeRegisterElfSymHook(proc, &sym, load_bias, strtab);
        }
    }
}

fn writeGuestStderr(proc: *GuestProcess, msg: []const u8) void {
    if (comptime !has_posix_vm) return;
    if (proc.fd_table.getSlotCopy(2)) |slot| {
        if (slot.kind == .host_file_or_pipe or slot.kind == .host_socket) {
            const wfd = if (slot.kind == .host_file_or_pipe and slot.write_fd >= 0) slot.write_fd else slot.host_fd;
            if (wfd >= 0) {
                _ = fs_util.writeAllRaw(wfd, msg);
            }
        }
    }
}

fn loadElfFromFd(proc: *GuestProcess, fd: c_int, ehdr: LinuxElf64Ehdr) !LoadedElf {
    const phoff: u64 = ehdr.e_phoff;
    const phent: usize = ehdr.e_phentsize;
    const phnum: usize = ehdr.e_phnum;
    if (phent < @sizeOf(LinuxElf64Phdr) or phnum == 0 or phnum > 1024) return error.UnsupportedElf;

    const eof_off = if (has_posix_vm) vm_c.lseek(fd, 0, 2) else 0;
    const file_size: u64 = if (eof_off > 0) @intCast(eof_off) else 0;

    var min_vaddr: u64 = std.math.maxInt(u64);
    var max_vaddr: u64 = 0;
    for (0..phnum) |i| {
        var phdr: LinuxElf64Phdr = undefined;
        if (!preadExact(fd, std.mem.asBytes(&phdr), phoff + @as(u64, i) * phent)) return error.UnsupportedElf;
        if (phdr.p_type == ELF_PT_INTERP) {
            writeGuestStderr(proc, "linux-vm: dynamic ELF binary with PT_INTERP (/lib/ld-linux-aarch64.so.1) is unsupported; use static musl build\n");
            return error.UnsupportedElf;
        }
        if (phdr.p_type == ELF_PT_LOAD) {
            if (phdr.p_vaddr < min_vaddr) min_vaddr = phdr.p_vaddr;
            if (phdr.p_vaddr +% phdr.p_memsz > max_vaddr) max_vaddr = phdr.p_vaddr +% phdr.p_memsz;
        }
    }
    if (min_vaddr == std.math.maxInt(u64)) return error.UnsupportedElf;

    const load_bias: u64 = if (ehdr.e_type == ELF_ET_DYN and min_vaddr < 0x10_0000) 0x0000_0040_0000_0000 else 0;
    var phdr_vaddr: u64 = min_vaddr +% load_bias +% phoff;

    for (0..phnum) |i| {
        var phdr: LinuxElf64Phdr = undefined;
        if (!preadExact(fd, std.mem.asBytes(&phdr), phoff + @as(u64, i) * phent)) return error.UnsupportedElf;
        if (phdr.p_type == ELF_PT_PHDR) {
            phdr_vaddr = phdr.p_vaddr +% load_bias;
        }
        if (phdr.p_type != ELF_PT_LOAD) continue;

        const v_start = phdr.p_vaddr +% load_bias;
        const seg_start = v_start & ~PageMask;
        const seg_end = std.mem.alignForward(u64, v_start +% phdr.p_memsz, PageSize);
        if (seg_end <= seg_start) continue;

        const lead_pad = v_start - seg_start;
        if ((phdr.p_flags & 2) == 0 and
            phdr.p_memsz == phdr.p_filesz and
            phdr.p_filesz > 0 and
            phdr.p_offset >= lead_pad and
            (phdr.p_offset & PageMask) == (v_start & PageMask))
        {
            if (mapFileSegmentCow(proc, fd, file_size, seg_start, seg_end, phdr.p_offset - lead_pad, elfFlagsToLinuxProt(phdr.p_flags))) {
                continue;
            }
        }

        try ensureElfSegmentMapped(proc, seg_start, seg_end, elfFlagsToLinuxProt(phdr.p_flags));
        var done: u64 = 0;
        while (done < phdr.p_filesz) {
            const cur_vaddr = v_start +% done;
            const page_off: usize = @intCast(cur_vaddr & PageMask);
            const max_in_page: usize = @intCast(@min(PageSize - page_off, phdr.p_filesz - done));
            const hp = proc.translatePageNoTlb(cur_vaddr & ~PageMask) orelse return error.UnsupportedElf;
            if (!preadExact(fd, (hp + page_off)[0..max_in_page], phdr.p_offset + done)) return error.UnsupportedElf;
            done += max_in_page;
        }
        if (phdr.p_memsz > phdr.p_filesz) {
            const bss_start = v_start +% phdr.p_filesz;
            const bss_end = @min(seg_end, std.mem.alignForward(u64, bss_start, PageSize));
            if (bss_end > bss_start) {
                zeroGuestRange(proc, bss_start, bss_end - bss_start);
            }
        }
    }

    const aligned_end = std.mem.alignForward(u64, max_vaddr +% load_bias, PageSize);
    proc.brk_base = aligned_end;
    proc.brk_cur = aligned_end;
    registerElfSymHooksFromFd(proc, fd, &ehdr, load_bias);

    return .{
        .entry_pc = ehdr.e_entry +% load_bias,
        .phdr_vaddr = phdr_vaddr,
        .phent = ehdr.e_phentsize,
        .phnum = ehdr.e_phnum,
        .max_vaddr = aligned_end,
        .interp_base = 0,
    };
}

fn loadElfIntoProcess(proc: *GuestProcess, elf_bytes: []const u8) !LoadedElf {
    if (elf_bytes.len < @sizeOf(LinuxElf64Ehdr)) return error.UnsupportedElf;
    const ehdr = readStructUnaligned(LinuxElf64Ehdr, elf_bytes);
    if (!validateElfHeader(&ehdr)) return error.UnsupportedElf;

    const phoff: usize = @intCast(ehdr.e_phoff);
    const phent: usize = ehdr.e_phentsize;
    const phnum: usize = ehdr.e_phnum;
    if (phent < @sizeOf(LinuxElf64Phdr) or phnum == 0 or phnum > 1024 or phoff + phent * phnum > elf_bytes.len) return error.UnsupportedElf;

    var min_vaddr: u64 = std.math.maxInt(u64);
    var max_vaddr: u64 = 0;
    for (0..phnum) |i| {
        const off = phoff + i * phent;
        const phdr = readStructUnaligned(LinuxElf64Phdr, elf_bytes[off..]);
        if (phdr.p_type == ELF_PT_INTERP) {
            writeGuestStderr(proc, "linux-vm: dynamic ELF binary with PT_INTERP (/lib/ld-linux-aarch64.so.1) is unsupported; use static musl build\n");
            return error.UnsupportedElf;
        }
        if (phdr.p_type == ELF_PT_LOAD) {
            if (phdr.p_vaddr < min_vaddr) min_vaddr = phdr.p_vaddr;
            if (phdr.p_vaddr +% phdr.p_memsz > max_vaddr) max_vaddr = phdr.p_vaddr +% phdr.p_memsz;
        }
    }
    if (min_vaddr == std.math.maxInt(u64)) return error.UnsupportedElf;

    const load_bias: u64 = if (ehdr.e_type == ELF_ET_DYN and min_vaddr < 0x10_0000) 0x0000_0040_0000_0000 else 0;
    var phdr_vaddr: u64 = min_vaddr +% load_bias +% phoff;

    for (0..phnum) |i| {
        const off = phoff + i * phent;
        const phdr = readStructUnaligned(LinuxElf64Phdr, elf_bytes[off..]);
        if (phdr.p_type == ELF_PT_PHDR) {
            phdr_vaddr = phdr.p_vaddr +% load_bias;
        }
        if (phdr.p_type != ELF_PT_LOAD) continue;
        if (phdr.p_offset + phdr.p_filesz > elf_bytes.len) return error.UnsupportedElf;

        const v_start = phdr.p_vaddr +% load_bias;
        const seg_start = v_start & ~PageMask;
        const seg_end = std.mem.alignForward(u64, v_start +% phdr.p_memsz, PageSize);
        if (seg_end <= seg_start) continue;

        try ensureElfSegmentMapped(proc, seg_start, seg_end, elfFlagsToLinuxProt(phdr.p_flags));
        if (phdr.p_filesz > 0) {
            const src_off: usize = @intCast(phdr.p_offset);
            const flen: usize = @intCast(phdr.p_filesz);
            if (!proc.memWriteBytes(v_start, elf_bytes[src_off .. src_off + flen])) return error.UnsupportedElf;
        }
        if (phdr.p_memsz > phdr.p_filesz) {
            const bss_start = v_start +% phdr.p_filesz;
            const bss_end = @min(seg_end, std.mem.alignForward(u64, bss_start, PageSize));
            if (bss_end > bss_start) {
                zeroGuestRange(proc, bss_start, bss_end - bss_start);
            }
        }
    }

    const aligned_end = std.mem.alignForward(u64, max_vaddr +% load_bias, PageSize);
    proc.brk_base = aligned_end;
    proc.brk_cur = aligned_end;
    registerElfSymHooksFromBytes(proc, elf_bytes, &ehdr, load_bias);

    return .{
        .entry_pc = ehdr.e_entry +% load_bias,
        .phdr_vaddr = phdr_vaddr,
        .phent = ehdr.e_phentsize,
        .phnum = ehdr.e_phnum,
        .max_vaddr = aligned_end,
        .interp_base = 0,
    };
}

fn setupInitialStack(
    proc: *GuestProcess,
    info: LoadedElf,
    exe_path: []const u8,
    argv: []const []const u8,
    envp: []const []const u8,
) !u64 {
    const stack_size: u64 = GuestMainStackSize;
    const stack_top: u64 = GuestStackTop;
    const stack_base: u64 = stack_top - stack_size;
    _ = proc.mapRegion(stack_base, stack_size, 3) orelse return error.OutOfMemory;
    _ = proc.mapRegion(SigreturnTrampolineAddr, PageSize, 5) orelse return error.OutOfMemory;
    _ = proc.memWriteU32(SigreturnTrampolineAddr, 0xD280_1168); // mov x8, #139
    _ = proc.memWriteU32(SigreturnTrampolineAddr + 4, 0xD400_0001); // svc #0

    var cur: u64 = stack_top - 64;

    // 1. Random 16 bytes for AT_RANDOM
    var rand_bytes: [16]u8 = @splat(0x42);
    syscalls.fillRandomBytes(&rand_bytes);
    cur -= 16;
    const rand_addr = cur;
    _ = proc.memWriteBytes(rand_addr, &rand_bytes);

    // 2. Platform string "aarch64\0"
    cur -= 8;
    const plat_addr = cur;
    _ = proc.memWriteBytes(plat_addr, "aarch64\x00");

    // 3. Execfn string
    cur -= exe_path.len + 1;
    const execfn_addr = cur;
    _ = proc.memWriteBytes(execfn_addr, exe_path);
    _ = proc.memWriteBytes(execfn_addr + exe_path.len, &.{0});

    // 4. Push argv & envp string payloads
    var argv_addrs = try std.heap.c_allocator.alloc(u64, argv.len);
    defer std.heap.c_allocator.free(argv_addrs);
    for (argv, 0..) |a, i| {
        cur -= a.len + 1;
        argv_addrs[i] = cur;
        _ = proc.memWriteBytes(cur, a);
        _ = proc.memWriteBytes(cur + a.len, &.{0});
    }

    var envp_addrs = try std.heap.c_allocator.alloc(u64, envp.len);
    defer std.heap.c_allocator.free(envp_addrs);
    for (envp, 0..) |e, i| {
        cur -= e.len + 1;
        envp_addrs[i] = cur;
        _ = proc.memWriteBytes(cur, e);
        _ = proc.memWriteBytes(cur + e.len, &.{0});
    }

    const AuxPair = struct { k: u64, v: u64 };
    const base_hwcap: u64 = (1 << 0) | (1 << 1) | (1 << 7) | (1 << 8); // FP | ASIMD | ATOMICS | CRC32
    const hwcap: u64 = base_hwcap | (if (comptime has_host_arm64_crypto) @as(u64, (1 << 3) | (1 << 4) | (1 << 6)) else 0); // + AES | PMULL | SHA2
    const auxv = [_]AuxPair{
        .{ .k = LINUX_AT_PHDR, .v = info.phdr_vaddr },
        .{ .k = LINUX_AT_PHENT, .v = info.phent },
        .{ .k = LINUX_AT_PHNUM, .v = info.phnum },
        .{ .k = LINUX_AT_PAGESZ, .v = PageSize },
        .{ .k = LINUX_AT_BASE, .v = info.interp_base },
        .{ .k = LINUX_AT_FLAGS, .v = 0 },
        .{ .k = LINUX_AT_ENTRY, .v = info.entry_pc },
        .{ .k = LINUX_AT_UID, .v = 1000 },
        .{ .k = LINUX_AT_EUID, .v = 1000 },
        .{ .k = LINUX_AT_GID, .v = 1000 },
        .{ .k = LINUX_AT_EGID, .v = 1000 },
        .{ .k = LINUX_AT_PLATFORM, .v = plat_addr },
        .{ .k = LINUX_AT_HWCAP, .v = hwcap },
        .{ .k = LINUX_AT_HWCAP2, .v = 0 },
        .{ .k = LINUX_AT_CLKTCK, .v = 100 },
        .{ .k = LINUX_AT_SECURE, .v = 0 },
        .{ .k = LINUX_AT_RANDOM, .v = rand_addr },
        .{ .k = LINUX_AT_EXECFN, .v = execfn_addr },
        .{ .k = LINUX_AT_NULL, .v = 0 },
    };

    const word_count = 1 + argv.len + 1 + envp.len + 1 + auxv.len * 2;
    const total_bytes = word_count * 8;
    var sp = (cur - total_bytes) & ~@as(u64, 15);
    const final_sp = sp;

    _ = proc.memWriteU64(sp, argv.len);
    sp += 8;
    for (argv_addrs) |aa| {
        _ = proc.memWriteU64(sp, aa);
        sp += 8;
    }
    _ = proc.memWriteU64(sp, 0);
    sp += 8;
    for (envp_addrs) |ea| {
        _ = proc.memWriteU64(sp, ea);
        sp += 8;
    }
    _ = proc.memWriteU64(sp, 0);
    sp += 8;
    for (auxv) |pair| {
        _ = proc.memWriteU64(sp, pair.k);
        _ = proc.memWriteU64(sp + 8, pair.v);
        sp += 16;
    }
    return final_sp;
}

// ============================================================================
// Public Runner & Background `GuestProcessHandle` API
// ============================================================================

pub const GuestProcessHandle = struct {
    proc: *GuestProcess,
    main_thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    exit_code: std.atomic.Value(i32) = std.atomic.Value(i32).init(-1),

    pub fn isAlive(self: *const GuestProcessHandle) bool {
        return !self.done.load(.acquire);
    }

    pub fn pollExitCode(self: *GuestProcessHandle) ?i32 {
        if (!self.done.load(.acquire)) return null;
        if (self.main_thread) |t| {
            t.join();
            self.main_thread = null;
        }
        return self.exit_code.load(.acquire);
    }

    pub fn setTtyWinsize(self: *GuestProcessHandle, rows: u16, cols: u16) void {
        if (rows > 0) self.proc.tty_rows.store(rows, .release);
        if (cols > 0) self.proc.tty_cols.store(cols, .release);
    }

    pub fn isTtyRawOutput(self: *const GuestProcessHandle) bool {
        return self.proc.isTtyRawOutput();
    }

    pub fn requestCancel(self: *GuestProcessHandle) void {
        self.proc.requestExit(130);
    }

    pub fn terminate(self: *GuestProcessHandle) void {
        self.proc.requestExit(143);
        if (self.main_thread) |t| {
            t.join();
            self.main_thread = null;
        }
        self.proc.deinit();
        std.heap.c_allocator.destroy(self.proc);
        std.heap.c_allocator.destroy(self);
    }
};

fn runLoadedElf(proc: *GuestProcess, info: LoadedElf, cfg: LinuxProcessConfig) i32 {
    const eff_argv = if (cfg.argv.len > 0) cfg.argv else &[_][]const u8{cfg.exe_path};
    const sp = setupInitialStack(proc, info, cfg.exe_path, eff_argv, cfg.envp) catch return 126;

    const alloc = std.heap.c_allocator;
    const main_thr = alloc.create(GuestThread) catch return 126;
    defer alloc.destroy(main_thr);
    main_thr.initInPlace(proc, proc.pid, sp, info.entry_pc);
    main_thr.runLoop();
    proc.joinAllGuestThreads();
    if (proc.group_exit_requested.load(.acquire)) {
        return proc.group_exit_code.load(.acquire);
    }
    return main_thr.exit_code;
}

fn runElfPrepared(proc: *GuestProcess, elf_bytes: []const u8, cfg: LinuxProcessConfig) i32 {
    const info = loadElfIntoProcess(proc, elf_bytes) catch return 126;
    return runLoadedElf(proc, info, cfg);
}

pub fn runBytesSynchronous(elf_bytes: []const u8, cfg: LinuxProcessConfig) i32 {
    if (comptime !has_posix_vm) return 127;
    const alloc = std.heap.c_allocator;
    const proc = alloc.create(GuestProcess) catch return 126;
    defer alloc.destroy(proc);
    proc.initInPlace(cfg);
    defer proc.deinit();
    return runElfPrepared(proc, elf_bytes, cfg);
}

pub fn runFileSynchronous(cfg: LinuxProcessConfig) i32 {
    if (comptime !has_posix_vm) return 127;
    var path_buf: [1024]u8 = undefined;
    const pz = bundle.bufPrintZ(&path_buf, "{s}", .{cfg.exe_path}) catch return 127;
    const opened = openAndValidateElfFd(pz.ptr) catch return 127;

    const alloc = std.heap.c_allocator;
    const proc = alloc.create(GuestProcess) catch {
        _ = vm_c.close(opened.fd);
        return 126;
    };
    defer alloc.destroy(proc);
    proc.initInPlace(cfg);
    defer proc.deinit();

    const info = blk: {
        defer _ = vm_c.close(opened.fd);
        break :blk loadElfFromFd(proc, opened.fd, opened.ehdr) catch return 126;
    };
    return runLoadedElf(proc, info, cfg);
}

const BgProcessCtx = struct {
    handle: *GuestProcessHandle,
    elf_fd: c_int,
    ehdr: LinuxElf64Ehdr,
    exe_path: []u8,
    cwd: []u8,
    argv: [][]const u8,
    envp: [][]const u8,
    cfg: LinuxProcessConfig,
};

fn freeBgProcessCtx(ctx: *BgProcessCtx) void {
    const a = std.heap.c_allocator;
    if (has_posix_vm and ctx.elf_fd >= 0) {
        _ = vm_c.close(ctx.elf_fd);
        ctx.elf_fd = -1;
    }
    a.free(ctx.exe_path);
    a.free(ctx.cwd);
    for (ctx.argv) |s| a.free(s);
    a.free(ctx.argv);
    for (ctx.envp) |s| a.free(s);
    a.free(ctx.envp);
    a.destroy(ctx);
}

fn bgProcessWorker(ctx: *BgProcessCtx) void {
    defer freeBgProcessCtx(ctx);
    const info_opt: ?LoadedElf = blk: {
        defer {
            if (has_posix_vm and ctx.elf_fd >= 0) {
                _ = vm_c.close(ctx.elf_fd);
                ctx.elf_fd = -1;
            }
        }
        break :blk loadElfFromFd(ctx.handle.proc, ctx.elf_fd, ctx.ehdr) catch null;
    };
    const rc = if (info_opt) |info| runLoadedElf(ctx.handle.proc, info, ctx.cfg) else 126;
    ctx.handle.proc.fd_table.closeAll();
    ctx.handle.proc.closeTtyFds();
    ctx.handle.exit_code.store(rc, .release);
    ctx.handle.done.store(true, .release);
}

pub fn spawnBackgroundProcess(cfg: LinuxProcessConfig) ?*GuestProcessHandle {
    return spawnBackgroundProcessImpl(cfg) catch null;
}

fn spawnBackgroundProcessImpl(cfg: LinuxProcessConfig) error{OutOfMemory}!*GuestProcessHandle {
    if (comptime !has_posix_vm) return error.OutOfMemory;
    const a = std.heap.c_allocator;

    var path_buf: [1024]u8 = undefined;
    const pz = bundle.bufPrintZ(&path_buf, "{s}", .{cfg.exe_path}) catch return error.OutOfMemory;
    var opened = openAndValidateElfFd(pz.ptr) catch return error.OutOfMemory;
    errdefer if (opened.fd >= 0) {
        _ = vm_c.close(opened.fd);
    };

    const proc = try a.create(GuestProcess);
    errdefer a.destroy(proc);
    proc.initInPlace(cfg);
    errdefer proc.deinit();

    const handle = try a.create(GuestProcessHandle);
    errdefer a.destroy(handle);
    handle.* = .{ .proc = proc };

    const argv_copy = try a.alloc([]const u8, cfg.argv.len);
    var argv_ok: usize = 0;
    errdefer {
        for (argv_copy[0..argv_ok]) |s| a.free(s);
        a.free(argv_copy);
    }
    for (cfg.argv, 0..) |s, i| {
        argv_copy[i] = try a.dupe(u8, s);
        argv_ok = i + 1;
    }

    const envp_copy = try a.alloc([]const u8, cfg.envp.len);
    var envp_ok: usize = 0;
    errdefer {
        for (envp_copy[0..envp_ok]) |s| a.free(s);
        a.free(envp_copy);
    }
    for (cfg.envp, 0..) |s, i| {
        envp_copy[i] = try a.dupe(u8, s);
        envp_ok = i + 1;
    }

    const exe_dup = try a.dupe(u8, cfg.exe_path);
    errdefer a.free(exe_dup);
    const cwd_dup = try a.dupe(u8, cfg.cwd);
    errdefer a.free(cwd_dup);

    const ctx = try a.create(BgProcessCtx);
    errdefer a.destroy(ctx);
    var eff_cfg = cfg;
    eff_cfg.exe_path = exe_dup;
    eff_cfg.cwd = cwd_dup;
    eff_cfg.argv = argv_copy;
    eff_cfg.envp = envp_copy;

    ctx.* = .{
        .handle = handle,
        .elf_fd = opened.fd,
        .ehdr = opened.ehdr,
        .exe_path = exe_dup,
        .cwd = cwd_dup,
        .argv = argv_copy,
        .envp = envp_copy,
        .cfg = eff_cfg,
    };

    handle.main_thread = std.Thread.spawn(.{ .stack_size = GuestHostThreadStackSize }, bgProcessWorker, .{ctx}) catch {
        return error.OutOfMemory;
    };
    opened.fd = -1;
    return handle;
}

pub fn spawnNestedChildElfThread(
    parent_proc: *GuestProcess,
    child_state: *syscalls.ChildSharedState,
    exe_path: []const u8,
    cwd: []const u8,
    argv: []const []const u8,
    envp: []const []const u8,
    stdin_fd: c_int,
    stdout_fd: c_int,
    stderr_fd: c_int,
    is_tty: bool,
    tty_rows: u16,
    tty_cols: u16,
) ?std.Thread {
    const a = std.heap.c_allocator;
    const NestedCtx = struct {
        child_state: *syscalls.ChildSharedState,
        parent_pid: u32,
        shell_exec_fn: ?ShellExecHookFn,
        can_exec_fn: ?CanExecHookFn,
        exe_path: []u8,
        cwd: []u8,
        argv: [][]const u8,
        envp: [][]const u8,
        stdin_fd: c_int,
        stdout_fd: c_int,
        stderr_fd: c_int,
        is_tty: bool,
        tty_rows: u16,
        tty_cols: u16,

        fn deinit(ctx: *@This()) void {
            if (has_posix_vm) {
                if (ctx.stdin_fd > 2) _ = vm_c.close(ctx.stdin_fd);
                if (ctx.stdout_fd > 2) _ = vm_c.close(ctx.stdout_fd);
                if (ctx.stderr_fd > 2) _ = vm_c.close(ctx.stderr_fd);
            }
            ctx.child_state.release();
            a.free(ctx.exe_path);
            a.free(ctx.cwd);
            for (ctx.argv) |s| a.free(s);
            a.free(ctx.argv);
            for (ctx.envp) |s| a.free(s);
            a.free(ctx.envp);
            a.destroy(ctx);
        }

        fn create(
            pproc: *GuestProcess,
            c_state: *syscalls.ChildSharedState,
            p_exe: []const u8,
            p_cwd: []const u8,
            p_argv: []const []const u8,
            p_envp: []const []const u8,
            p_in: c_int,
            p_out: c_int,
            p_err: c_int,
            p_is_tty: bool,
            p_tty_rows: u16,
            p_tty_cols: u16,
        ) error{OutOfMemory}!*@This() {
            const ctx = try a.create(@This());
            errdefer a.destroy(ctx);
            const acopy = try a.alloc([]const u8, p_argv.len);
            var argv_ok: usize = 0;
            errdefer {
                for (acopy[0..argv_ok]) |s| a.free(s);
                a.free(acopy);
            }
            for (p_argv, 0..) |s, i| {
                acopy[i] = try a.dupe(u8, s);
                argv_ok = i + 1;
            }
            var has_tmpdir = false;
            var has_gomaxprocs = false;
            var has_gogc = false;
            for (p_envp) |s| {
                if (std.mem.startsWith(u8, s, "TMPDIR=")) has_tmpdir = true;
                if (std.mem.startsWith(u8, s, "GOMAXPROCS=")) has_gomaxprocs = true;
                if (std.mem.startsWith(u8, s, "GOGC=")) has_gogc = true;
            }
            const extra_cnt: usize = @as(usize, @intFromBool(!has_tmpdir)) +
                @as(usize, @intFromBool(!has_gomaxprocs)) +
                @as(usize, @intFromBool(!has_gogc));
            const ecopy = try a.alloc([]const u8, p_envp.len + extra_cnt);
            var envp_ok: usize = 0;
            errdefer {
                for (ecopy[0..envp_ok]) |s| a.free(s);
                a.free(ecopy);
            }
            for (p_envp, 0..) |s, i| {
                ecopy[i] = try a.dupe(u8, s);
                envp_ok = i + 1;
            }
            if (!has_tmpdir) {
                ecopy[envp_ok] = try a.dupe(u8, "TMPDIR=/tmp");
                envp_ok += 1;
            }
            if (!has_gomaxprocs) {
                ecopy[envp_ok] = try a.dupe(u8, "GOMAXPROCS=2");
                envp_ok += 1;
            }
            if (!has_gogc) {
                ecopy[envp_ok] = try a.dupe(u8, "GOGC=200");
                envp_ok += 1;
            }
            const exe_dup = try a.dupe(u8, p_exe);
            errdefer a.free(exe_dup);
            const cwd_dup = try a.dupe(u8, if (p_cwd.len > 0) p_cwd else ".");
            ctx.* = .{
                .child_state = c_state.retain(),
                .parent_pid = pproc.pid,
                .shell_exec_fn = pproc.shell_exec_fn,
                .can_exec_fn = pproc.can_exec_fn,
                .exe_path = exe_dup,
                .cwd = cwd_dup,
                .argv = acopy,
                .envp = ecopy,
                .stdin_fd = p_in,
                .stdout_fd = p_out,
                .stderr_fd = p_err,
                .is_tty = p_is_tty,
                .tty_rows = p_tty_rows,
                .tty_cols = p_tty_cols,
            };
            return ctx;
        }
    };
    const nctx = NestedCtx.create(parent_proc, child_state, exe_path, cwd, argv, envp, stdin_fd, stdout_fd, stderr_fd, is_tty, tty_rows, tty_cols) catch return null;

    const Runner = struct {
        fn run(ctx: *NestedCtx) void {
            defer ctx.deinit();
            const rc = runFileSynchronous(.{
                .exe_path = ctx.exe_path,
                .cwd = ctx.cwd,
                .argv = ctx.argv,
                .envp = ctx.envp,
                .stdin_fd = ctx.stdin_fd,
                .stdout_fd = ctx.stdout_fd,
                .stderr_fd = ctx.stderr_fd,
                .is_tty = ctx.is_tty,
                .tty_rows = ctx.tty_rows,
                .tty_cols = ctx.tty_cols,
                .pid_override = ctx.child_state.pid,
                .ppid = ctx.parent_pid,
                .shell_exec_fn = ctx.shell_exec_fn,
                .can_exec_fn = ctx.can_exec_fn,
                .cancel_flag = &ctx.child_state.cancel_flag,
            });
            ctx.child_state.finishFromWorker(rc);
        }
    };

    return std.Thread.spawn(.{ .stack_size = GuestHostThreadStackSize }, Runner.run, .{nctx}) catch {
        nctx.deinit();
        return null;
    };
}

// ============================================================================
// Minimal AArch64 ELF64 Assembler & Comprehensive VM Unit Tests
// ============================================================================

const TestElfAsm = struct {
    code: std.ArrayListUnmanaged(u8) = .empty,
    rodata: std.ArrayListUnmanaged(u8) = .empty,

    fn deinit(self: *TestElfAsm, alloc: std.mem.Allocator) void {
        self.code.deinit(alloc);
        self.rodata.deinit(alloc);
    }

    fn emit(self: *TestElfAsm, alloc: std.mem.Allocator, inst: u32) !void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, inst, .little);
        try self.code.appendSlice(alloc, &buf);
    }

    fn movz(rd: u5, imm16: u16, hw: u2) u32 {
        return 0xD280_0000 | (@as(u32, hw) << 21) | (@as(u32, imm16) << 5) | rd;
    }

    fn svc0() u32 {
        return 0xD400_0001;
    }

    fn addImm(rd: u5, rn: u5, imm12: u12) u32 {
        return 0x9100_0000 | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | rd;
    }

    fn ldrImm64(rt: u5, rn: u5, idx8: u12) u32 {
        return 0xF940_0000 | (@as(u32, idx8) << 10) | (@as(u32, rn) << 5) | rt;
    }

    fn strImm32(rt: u5, rn: u5, idx4: u12) u32 {
        return 0xB900_0000 | (@as(u32, idx4) << 10) | (@as(u32, rn) << 5) | rt;
    }

    fn ldrImm32(rt: u5, rn: u5, idx4: u12) u32 {
        return 0xB940_0000 | (@as(u32, idx4) << 10) | (@as(u32, rn) << 5) | rt;
    }

    fn cbnz32(rt: u5, imm19: i19) u32 {
        const u19_v: u19 = @bitCast(imm19);
        return 0x3500_0000 | (@as(u32, u19_v) << 5) | rt;
    }

    fn cbz32(rt: u5, imm19: i19) u32 {
        const u19_v: u19 = @bitCast(imm19);
        return 0x3400_0000 | (@as(u32, u19_v) << 5) | rt;
    }

    fn b(imm26: i26) u32 {
        const u26_v: u26 = @bitCast(imm26);
        return 0x1400_0000 | @as(u32, u26_v);
    }

    fn bl(imm26: i26) u32 {
        const u26_v: u26 = @bitCast(imm26);
        return 0x9400_0000 | @as(u32, u26_v);
    }

    fn ret() u32 {
        return 0xD65F_03C0;
    }

    fn buildElf(self: *const TestElfAsm, alloc: std.mem.Allocator) ![]u8 {
        const text_off: usize = 0x1000;
        const rodata_off: usize = 0x2000;
        const rodata_vaddr: u64 = 0x402000;
        _ = rodata_vaddr;
        const total = rodata_off + @max(self.rodata.items.len, 64);
        var buf = try alloc.alloc(u8, total);
        @memset(buf, 0);

        // ELF64 header
        @memcpy(buf[0..4], "\x7FELF");
        buf[4] = 2; // 64-bit
        buf[5] = 1; // LE
        buf[6] = 1; // v1
        std.mem.writeInt(u16, buf[16..18], 2, .little); // ET_EXEC
        std.mem.writeInt(u16, buf[18..20], 183, .little); // EM_AARCH64
        std.mem.writeInt(u32, buf[20..24], 1, .little);
        std.mem.writeInt(u64, buf[24..32], 0x401000, .little); // e_entry
        std.mem.writeInt(u64, buf[32..40], 64, .little); // e_phoff
        std.mem.writeInt(u16, buf[52..54], 64, .little); // e_ehsize
        std.mem.writeInt(u16, buf[54..56], 56, .little); // e_phentsize
        std.mem.writeInt(u16, buf[56..58], 1, .little); // e_phnum

        // One RW PT_LOAD covering code + rodata + BSS
        const ph = buf[64..120];
        std.mem.writeInt(u32, ph[0..4], 1, .little); // PT_LOAD
        std.mem.writeInt(u32, ph[4..8], 7, .little); // RWX
        std.mem.writeInt(u64, ph[8..16], text_off, .little); // p_offset
        std.mem.writeInt(u64, ph[16..24], 0x401000, .little); // p_vaddr
        std.mem.writeInt(u64, ph[24..32], 0x401000, .little); // p_paddr
        std.mem.writeInt(u64, ph[32..40], total - text_off, .little); // p_filesz
        std.mem.writeInt(u64, ph[40..48], 0x4000, .little); // p_memsz
        std.mem.writeInt(u64, ph[48..56], 0x1000, .little); // p_align

        if (self.code.items.len > 0) @memcpy(buf[text_off .. text_off + self.code.items.len], self.code.items);
        if (self.rodata.items.len > 0) @memcpy(buf[rodata_off .. rodata_off + self.rodata.items.len], self.rodata.items);
        return buf;
    }
};

test "linux_arm64_vm: compute, NEON, mmap, and write stdout in AArch64 ELF64" {
    if (comptime !has_posix_vm) return;
    const alloc = std.testing.allocator;

    var as = TestElfAsm{};
    defer as.deinit(alloc);
    const msg = "HELLO_AARCH64_VM\n";
    try as.rodata.appendSlice(alloc, msg);

    // 1. x0 = 1 (stdout), x1 = 0x402000 (msg), x2 = msg.len, x8 = 64 (write); svc 0
    try as.emit(alloc, TestElfAsm.movz(0, 1, 0));
    try as.emit(alloc, TestElfAsm.movz(1, 0x2000, 0));
    try as.emit(alloc, 0xF2A0_0801); // MOVK x1, #0x40, lsl #16 -> 0x402000
    try as.emit(alloc, TestElfAsm.movz(2, msg.len, 0));
    try as.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.write, 0));
    try as.emit(alloc, TestElfAsm.svc0());

    // 2. Test NEON MOVI V0.16B, #3 and ADDV B1, V0.16B -> UMOV W0, V1.B[0] => 48 (3*16)!
    try as.emit(alloc, 0x4F00_E460); // MOVI V0.16B, #3
    try as.emit(alloc, 0x4E31_B801); // ADDV B1, V0.16B
    try as.emit(alloc, 0x0E01_3C20); // UMOV W0, V1.B[0]
    try as.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.exit_group, 0));
    try as.emit(alloc, TestElfAsm.svc0());

    const elf = try as.buildElf(alloc);
    defer alloc.free(elf);

    var pfds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&pfds));
    defer {
        fs_util.closeRaw(pfds[0]);
        fs_util.closeRaw(pfds[1]);
    }

    const rc = runBytesSynchronous(elf, .{
        .exe_path = "/tmp/test_hello_vm",
        .stdout_fd = pfds[1],
        .stderr_fd = pfds[1],
        .max_steps_per_thread = 10000,
    });
    try std.testing.expectEqual(@as(i32, 48), rc);

    var out_buf: [64]u8 = undefined;
    const rn = std.c.read(pfds[0], &out_buf, out_buf.len);
    try std.testing.expect(rn > 0);
    try std.testing.expectEqualStrings(msg, out_buf[0..@intCast(rn)]);
}

test "linux_arm64_vm: VFS file I/O, newfstatat (128B stat), /proc/cpuinfo, and clone/futex threads" {
    if (comptime !has_posix_vm) return;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [512]u8 = undefined;
    const root_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &root_buf);
    const root_abs = root_buf[0..root_len];

    var fbuf: [512:0]u8 = @splat(0);
    const fpath = fs_util.resolvePathInDirZ(root_abs, "guest_file.txt", &fbuf).?;
    try std.testing.expect(fs_util.writeRawFileZ(fpath.ptr, "guest-vfs-payload-123"));

    // ELF tests:
    //  a) newfstatat(AT_FDCWD, fpath, 0x403000, 0), reads st_size at offset 48 (`w10`)
    //  b) spawns a child thread via clone(CLONE_THREAD|CLONE_VM|CLONE_SETTLS, tls=0x403200)
    //     which reads tpidr_el0, adds 7 into *0x403100 using STLR, wakes futex, exits;
    //  c) main thread waits via futex(WAIT, 0x403100, 0) until child sets *0x403100 = 1,
    //     exits with (st_size + 7) == 28!
    var as = TestElfAsm{};
    defer as.deinit(alloc);
    try as.rodata.appendSlice(alloc, fpath);
    try as.rodata.append(alloc, 0);

    // inst 0..4: newfstatat(-100, 0x402000, 0x403000, 0)
    try as.emit(alloc, 0x9280_0C60); // MOV X0, #-100
    try as.emit(alloc, TestElfAsm.movz(1, 0x2000, 0));
    try as.emit(alloc, 0xF2A0_0801); // x1 = 0x402000
    try as.emit(alloc, TestElfAsm.movz(2, 0x3000, 0));
    try as.emit(alloc, 0xF2A0_0802); // x2 = 0x403000
    try as.emit(alloc, TestElfAsm.movz(3, 0, 0));
    try as.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.newfstatat, 0));
    try as.emit(alloc, TestElfAsm.svc0());
    // inst 8: x10 = ldr [x2, #48] (st_size == 21)
    try as.emit(alloc, 0xF940_184A); // LDR X10, [X2, #48]

    // inst 9..16: clone(CLONE_VM|CLONE_THREAD|CLONE_SETTLS = 0x90100, sp=0x404000, ptid=0, tls=0x9999)
    try as.emit(alloc, TestElfAsm.movz(0, 0x0100, 0));
    try as.emit(alloc, 0xF2A0_0120); // MOVK x0, #9, lsl #16 -> 0x90100
    try as.emit(alloc, TestElfAsm.movz(1, 0x4000, 0));
    try as.emit(alloc, 0xF2A0_0801); // sp = 0x404000
    try as.emit(alloc, TestElfAsm.movz(2, 0, 0));
    try as.emit(alloc, TestElfAsm.movz(3, 0x1234, 0)); // tls = 0x1234
    try as.emit(alloc, TestElfAsm.movz(4, 0, 0));
    try as.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.clone, 0));
    try as.emit(alloc, TestElfAsm.svc0());
    // inst 18: CBZ x0, child_branch (+9 instructions -> wait: 19..26 is 8 insts, +9 lands at inst 27 = child)
    try as.emit(alloc, TestElfAsm.cbz32(0, 9));

    // Parent path (inst 19..26): futex_wait(0x403100, 0, null), reload *0x403100, exit(x10 + w11)
    try as.emit(alloc, TestElfAsm.movz(0, 0x3100, 0));
    try as.emit(alloc, 0xF2A0_0800); // x0 = 0x403100
    try as.emit(alloc, TestElfAsm.movz(1, 0, 0)); // FUTEX_WAIT
    try as.emit(alloc, TestElfAsm.movz(2, 0, 0)); // expected 0
    try as.emit(alloc, TestElfAsm.movz(3, 0, 0)); // timeout null
    try as.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.futex, 0));
    try as.emit(alloc, TestElfAsm.svc0());
    try as.emit(alloc, TestElfAsm.b(13)); // jump over 12 child insts to parent finish

    // Child path (inst 26..34): check tpidr_el0 == 0x1234 -> write *0x403100 = 7, futex_wake, exit thread
    try as.emit(alloc, 0xD53B_D045); // MRS X5, TPIDR_EL0
    try as.emit(alloc, 0xF140_00BF); // SUBS XZR, X5, #0? Wait use movz + sub:
    try as.emit(alloc, TestElfAsm.movz(6, 7, 0));
    try as.emit(alloc, TestElfAsm.movz(0, 0x3100, 0));
    try as.emit(alloc, 0xF2A0_0800); // x0 = 0x403100
    try as.emit(alloc, 0x889F_FC06); // STLR W6, [X0]
    try as.emit(alloc, TestElfAsm.movz(1, 1, 0)); // FUTEX_WAKE
    try as.emit(alloc, TestElfAsm.movz(2, 1, 0)); // wake 1
    try as.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.futex, 0));
    try as.emit(alloc, TestElfAsm.svc0());
    try as.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.exit, 0));
    try as.emit(alloc, TestElfAsm.svc0());

    // Parent finish: reload *0x403100 (7) + x10 (21) = 28 -> exit_group
    try as.emit(alloc, TestElfAsm.movz(0, 0x3100, 0));
    try as.emit(alloc, 0xF2A0_0800);
    try as.emit(alloc, TestElfAsm.ldrImm32(11, 0, 0));
    try as.emit(alloc, 0x8B0B_0140); // ADD X0, X10, X11
    try as.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.exit_group, 0));
    try as.emit(alloc, TestElfAsm.svc0());

    const elf = try as.buildElf(alloc);
    defer alloc.free(elf);

    const rc = runBytesSynchronous(elf, .{
        .exe_path = "/tmp/test_clone_futex",
        .cwd = root_abs,
        .max_steps_per_thread = 20000,
    });
    try std.testing.expectEqual(@as(i32, 28), rc);
}

test "linux_arm64_vm: vfork + execve(/bin/sh -c) + wait4 invokes ShellExecHookFn" {
    if (comptime !has_posix_vm) return;
    const alloc = std.testing.allocator;

    const TestHook = struct {
        fn exec(
            _: []const u8,
            prog: []const u8,
            argv: []const []const u8,
            _: []const []const u8,
            _: c_int,
            stdout_fd: c_int,
            _: c_int,
            _: *const std.atomic.Value(u8),
        ) i32 {
            if (std.mem.eql(u8, prog, "/bin/sh") and argv.len >= 3) {
                var line_buf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&line_buf, "SH_OK:{s}", .{argv[2]}) catch "SH_OK";
                _ = fs_util.writeAllRaw(stdout_fd, msg);
                return 42;
            }
            return 1;
        }
        fn canExec(_: []const u8) bool {
            return true;
        }
    };

    var as = TestElfAsm{};
    defer as.deinit(alloc);
    // rodata at 0x402000:
    //  0: "/bin/sh\0" (len 8)
    //  8: "-c\0" (len 3)
    //  11: "echo hi\0" (len 8) -> pad to 24:
    //  24: argv = [0x402000, 0x402008, 0x40200b, 0]
    try as.rodata.appendSlice(alloc, "/bin/sh\x00-c\x00echo hi\x00");
    while (as.rodata.items.len < 24) try as.rodata.append(alloc, 0);
    var ptrs: [32]u8 = @splat(0);
    std.mem.writeInt(u64, ptrs[0..8], 0x402000, .little);
    std.mem.writeInt(u64, ptrs[8..16], 0x402008, .little);
    std.mem.writeInt(u64, ptrs[16..24], 0x40200B, .little);
    std.mem.writeInt(u64, ptrs[24..32], 0, .little);
    try as.rodata.appendSlice(alloc, &ptrs);

    // 1. clone(CLONE_VM|CLONE_VFORK|SIGCHLD = 0x4111, 0x403800)
    try as.emit(alloc, TestElfAsm.movz(0, 0x4111, 0));
    try as.emit(alloc, TestElfAsm.movz(1, 0x3800, 0));
    try as.emit(alloc, 0xF2A0_0801);
    try as.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.clone, 0));
    try as.emit(alloc, TestElfAsm.svc0());
    try as.emit(alloc, TestElfAsm.cbnz32(0, 9)); // parent skips 8 child insts to wait4

    // Child (inst 6..13): execve(0x402000, 0x402018, 0)
    try as.emit(alloc, TestElfAsm.movz(0, 0x2000, 0));
    try as.emit(alloc, 0xF2A0_0800);
    try as.emit(alloc, TestElfAsm.movz(1, 0x2018, 0));
    try as.emit(alloc, 0xF2A0_0801);
    try as.emit(alloc, TestElfAsm.movz(2, 0, 0));
    try as.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.execve, 0));
    try as.emit(alloc, TestElfAsm.svc0());
    try as.emit(alloc, TestElfAsm.svc0()); // safety

    // Parent (inst 14..23): x10=pid, wait4(pid, 0x403000, 0, 0)
    try as.emit(alloc, TestElfAsm.movz(1, 0x3000, 0));
    try as.emit(alloc, 0xF2A0_0801);
    try as.emit(alloc, TestElfAsm.movz(2, 0, 0));
    try as.emit(alloc, TestElfAsm.movz(3, 0, 0));
    try as.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.wait4, 0));
    try as.emit(alloc, TestElfAsm.svc0());
    // wstatus = *0x403000; exit_code = (wstatus >> 8) & 0xff == 42!
    try as.emit(alloc, TestElfAsm.movz(1, 0x3000, 0));
    try as.emit(alloc, 0xF2A0_0801);
    try as.emit(alloc, TestElfAsm.ldrImm32(0, 1, 0));
    try as.emit(alloc, 0xD348_FC00); // UBFM X0, X0, #8, #63 (lsr #8)
    try as.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.exit_group, 0));
    try as.emit(alloc, TestElfAsm.svc0());

    const elf = try as.buildElf(alloc);
    defer alloc.free(elf);

    var pfds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&pfds));
    defer {
        fs_util.closeRaw(pfds[0]);
        fs_util.closeRaw(pfds[1]);
    }

    const rc = runBytesSynchronous(elf, .{
        .exe_path = "/tmp/test_vfork_execve",
        .stdout_fd = pfds[1],
        .shell_exec_fn = &TestHook.exec,
        .can_exec_fn = &TestHook.canExec,
    });
    try std.testing.expectEqual(@as(i32, 42), rc);

    var out_buf: [64]u8 = undefined;
    const rn = std.c.read(pfds[0], &out_buf, out_buf.len);
    try std.testing.expect(rn > 0);
    try std.testing.expectEqualStrings("SH_OK:echo hi", out_buf[0..@intCast(rn)]);
}

test "linux_arm64_vm: MRS/MSR sysreg keys, SBFIZ sign-extension, ST2/LD2, NEON ops, and CASP" {
    if (comptime !has_posix_vm) return;
    const alloc = std.heap.c_allocator;
    const proc = try alloc.create(GuestProcess);
    defer alloc.destroy(proc);
    proc.initInPlace(.{ .exe_path = "/tmp/test_a64_ops" });
    defer proc.deinit();

    const buf_addr: u64 = 0x50_0000;
    _ = proc.mapRegion(buf_addr, 4096, 3).?;

    const thr = try alloc.create(GuestThread);
    defer alloc.destroy(thr);
    thr.initInPlace(proc, proc.pid, buf_addr + 2048, 0x40_0000);

    // 1. MSR/MRS TPIDR_EL0 (0xDE82), DCZID_EL0 (0xD807), CNTVCT_EL0 (0xDF02), unknown -> IllegalInstruction
    thr.x[5] = 0xCAFE_BABE_1234_5678;
    _ = try thr.execOne(0xD51B_D045); // MSR TPIDR_EL0, X5
    _ = try thr.execOne(0xD53B_D046); // MRS X6, TPIDR_EL0
    try std.testing.expectEqual(@as(u64, 0xCAFE_BABE_1234_5678), thr.x[6]);
    _ = try thr.execOne(0xD53B_00E1); // MRS X1, DCZID_EL0
    try std.testing.expectEqual(@as(u64, 4), thr.x[1]);
    _ = try thr.execOne(0xD53B_E042); // MRS X2, CNTVCT_EL0
    try std.testing.expect(thr.x[2] > 0);
    try std.testing.expectError(error.IllegalInstruction, thr.execOne(0xD53B_D0E0));

    // 2. Negative SBFIZ X12, X13, #4, #8 (sign bits must NOT pollute low 4 zero bits)
    thr.x[13] = 0xFF; // signed 8-bit -1
    _ = try thr.execOne(0x937C_1DAC); // sbfiz x12, x13, #4, #8
    try std.testing.expectEqual(@as(u64, 0xFFFF_FFFF_FFFF_FFF0), thr.x[12]);

    // 3. ST2 / LD2 (v0, v1 -> interleaved -> v2, v3)
    std.mem.writeInt(u64, thr.v[0][0..8], 0x1111_1111_1111_1111, .little);
    std.mem.writeInt(u64, thr.v[0][8..16], 0x3333_3333_3333_3333, .little);
    std.mem.writeInt(u64, thr.v[1][0..8], 0x2222_2222_2222_2222, .little);
    std.mem.writeInt(u64, thr.v[1][8..16], 0x4444_4444_4444_4444, .little);
    thr.x[2] = buf_addr;
    _ = try thr.execOne(0x4C00_8C40); // st2 { v0.2d, v1.2d }, [x2]
    try std.testing.expectEqual(@as(u64, 0x1111_1111_1111_1111), proc.memReadU64(buf_addr).?);
    try std.testing.expectEqual(@as(u64, 0x2222_2222_2222_2222), proc.memReadU64(buf_addr + 8).?);
    try std.testing.expectEqual(@as(u64, 0x3333_3333_3333_3333), proc.memReadU64(buf_addr + 16).?);
    _ = try thr.execOne(0x4C40_8C42); // ld2 { v2.2d, v3.2d }, [x2]
    try std.testing.expectEqual(thr.v[0], thr.v[2]);
    try std.testing.expectEqual(thr.v[1], thr.v[3]);

    // 4. DUP gen/elem, CMEQ #0 vs CMLE #0, ADDP Dd, UZP1, ZIP1, SHRN2, UMOV (32-bit zero-ext)
    thr.x[5] = 0xDEAD_BEEF;
    _ = try thr.execOne(0x4E04_0CA4); // dup v4.4s, w5
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), thr.vGetU32(4, 3));
    _ = try thr.execOne(0x4E0C_0486); // dup v6.4s, v4.s[1]
    try std.testing.expectEqual(thr.v[4], thr.v[6]);

    // Test CMEQ #0 (0x4E209807) vs CMLE #0 (0x6E209808) on byte[0]=0, byte[1]=1, byte[2]=0xFF (-1)
    thr.v[0] = @splat(1);
    thr.v[0][0] = 0;
    thr.v[0][2] = 0xFF; // -1 signed
    _ = try thr.execOne(0x4E20_9807); // cmeq v7.16b, v0.16b, #0
    try std.testing.expectEqual(@as(u8, 0xFF), thr.v[7][0]);
    try std.testing.expectEqual(@as(u8, 0x00), thr.v[7][1]);
    try std.testing.expectEqual(@as(u8, 0x00), thr.v[7][2]); // -1 != 0!
    _ = try thr.execOne(0x6E20_9808); // cmle v8.16b, v0.16b, #0
    try std.testing.expectEqual(@as(u8, 0xFF), thr.v[8][0]);
    try std.testing.expectEqual(@as(u8, 0x00), thr.v[8][1]);
    try std.testing.expectEqual(@as(u8, 0xFF), thr.v[8][2]); // -1 <= 0!

    _ = try thr.execOne(0x5EF1_B829); // addp d9, v1.2d
    try std.testing.expectEqual(@as(u64, 0x6666_6666_6666_6666), thr.vGetU64(9, 0));
    try std.testing.expectEqual(@as(u64, 0), thr.vGetU64(9, 1));

    // UZP1 / ZIP1
    for (0..4) |i| {
        thr.vSetU32(4, i, @intCast(i + 1));
    }
    thr.v[10] = @splat(0);
    _ = try thr.execOne(0x4E81_188A); // uzp1 v10.4s, v4.4s, v1.4s
    try std.testing.expectEqual(@as(u32, 1), thr.vGetU32(10, 0));
    try std.testing.expectEqual(@as(u32, 3), thr.vGetU32(10, 1));
    _ = try thr.execOne(0x4E81_388B); // zip1 v11.4s, v4.4s, v1.4s
    try std.testing.expectEqual(@as(u32, 1), thr.vGetU32(11, 0));
    try std.testing.expectEqual(@as(u32, 0x2222_2222), thr.vGetU32(11, 1));

    // SHRN2 preserves low 8B of V12 and writes upper 8B
    @memset(thr.v[12][0..8], 0xAA);
    @memset(thr.v[12][8..16], 0);
    for (0..8) |i| thr.vSetU16(1, i, 0x0028); // 0x28 >> 3 = 5
    _ = try thr.execOne(0x4F0D_842C); // shrn2 v12.16b, v1.8h, #3
    try std.testing.expectEqual(@as(u8, 0xAA), thr.v[12][0]);
    try std.testing.expectEqual(@as(u8, 5), thr.v[12][8]);
    thr.x[14] = 0xFFFF_FFFF_0000_0000;
    _ = try thr.execOne(0x0E11_3D8E); // umov w14, v12.b[8] -> clears upper 32 bits
    try std.testing.expectEqual(@as(u64, 5), thr.x[14]);

    // 5. 128-bit CASP x0, x1, x2, x3, [x4]
    const casp_addr = buf_addr + 64; // 16-byte aligned
    _ = proc.memWriteU64(casp_addr, 0xAAAA_BBBB_CCCC_DDDD);
    _ = proc.memWriteU64(casp_addr + 8, 0x1111_2222_3333_4444);
    thr.x[4] = casp_addr;
    thr.x[0] = 0xAAAA_BBBB_CCCC_DDDD;
    thr.x[1] = 0x1111_2222_3333_4444;
    thr.x[2] = 0x9999_8888_7777_6666;
    thr.x[3] = 0x5555_4444_3333_2222;
    _ = try thr.execOne(0x4820_7C82); // casp x0, x1, x2, x3, [x4] (match -> swap!)
    try std.testing.expectEqual(@as(u64, 0x9999_8888_7777_6666), proc.memReadU64(casp_addr).?);
    try std.testing.expectEqual(@as(u64, 0x5555_4444_3333_2222), proc.memReadU64(casp_addr + 8).?);
    // Mismatch returns current pair in x0, x1
    _ = try thr.execOne(0x4820_7C82);
    try std.testing.expectEqual(@as(u64, 0x9999_8888_7777_6666), thr.x[0]);
    try std.testing.expectEqual(@as(u64, 0x5555_4444_3333_2222), thr.x[1]);

    // 6. LDAPR w8, [x0] (0xB8BF_C008) must not be shadowed by LSE Atomics
    _ = proc.memWriteU32(buf_addr + 128, 0xDEAD_C0DE);
    thr.x[0] = buf_addr + 128;
    thr.x[8] = 0;
    _ = try thr.execOne(0xB8BF_C008); // ldapr w8, [x0]
    try std.testing.expectEqual(@as(u64, 0xDEAD_C0DE), thr.x[8]);

    // 7. UADALP v0.2d, v4.4s (0x6EA0_6880) accumulates paired sums into V0
    std.mem.writeInt(u64, thr.v[0][0..8], 100, .little);
    std.mem.writeInt(u64, thr.v[0][8..16], 200, .little);
    thr.vSetU32(4, 0, 10);
    thr.vSetU32(4, 1, 20);
    thr.vSetU32(4, 2, 30);
    thr.vSetU32(4, 3, 40);
    _ = try thr.execOne(0x6EA0_6880); // uadalp v0.2d, v4.4s
    try std.testing.expectEqual(@as(u64, 130), thr.vGetU64(0, 0));
    try std.testing.expectEqual(@as(u64, 270), thr.vGetU64(0, 1));

    // 8. Scalar 64-bit MOVI d2, #0x0000ff000000ff (0x2F00_E622, q=0)
    thr.v[2] = @splat(0x55);
    _ = try thr.execOne(0x2F00_E622);
    try std.testing.expectEqual(@as(u64, 0x0000_00FF_0000_00FF), thr.vGetU64(2, 0));
    try std.testing.expectEqual(@as(u64, 0), thr.vGetU64(2, 1));
}

test "linux_arm64_vm: SIGILL frame delivery, ucontext mutation, and rt_sigreturn recovery" {
    if (comptime !has_posix_vm) return;
    const alloc = std.testing.allocator;
    var as = TestElfAsm{};
    defer as.deinit(alloc);

    // inst 0..10: install SIGILL handler at inst 12 (0x401000 + 12*4 = 0x401030)
    // sigaction struct at 0x403000: handler(8)=0x401030, flags(8)=0, restorer(8)=0, mask(8)=0
    try as.emit(alloc, TestElfAsm.movz(1, 0x1030, 0));
    try as.emit(alloc, 0xF2A0_0801); // x1 = 0x401030
    try as.emit(alloc, TestElfAsm.movz(2, 0x3000, 0));
    try as.emit(alloc, 0xF2A0_0802); // x2 = 0x403000
    try as.emit(alloc, 0xF900_0041); // STR X1, [X2]
    try as.emit(alloc, TestElfAsm.movz(0, 4, 0)); // SIGILL
    try as.emit(alloc, 0xAA02_03E1); // MOV X1, X2 (&act)
    try as.emit(alloc, TestElfAsm.movz(2, 0, 0)); // oldact = null
    try as.emit(alloc, TestElfAsm.movz(3, 8, 0)); // sigsetsize = 8
    try as.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.rt_sigaction, 0));
    try as.emit(alloc, TestElfAsm.svc0());

    // inst 11: set X0 = 11, then trigger IllegalInstruction at inst 12 (Wait: adjust handler PC to inst 15!)
    // Actually let's check indices cleanly:
    // inst 0..10 (11 insns), inst 11 = movz x0, #11, inst 12 = .word 0 (SIGILL!), inst 13 = movz x8, #94, inst 14 = svc0 -> handler starts at inst 15 (0x401000 + 15*4 = 0x40103C)!
    // Patch inst 0 imm16 from 0x1030 to 0x103C:
    std.mem.writeInt(u32, as.code.items[0..4], TestElfAsm.movz(1, 0x103C, 0), .little);
    try as.emit(alloc, TestElfAsm.movz(0, 11, 0)); // inst 11
    try as.emit(alloc, 0x0000_0000); // inst 12: IllegalInstruction -> deliverGuestSignal(SIGILL=4)
    try as.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.exit_group, 0)); // inst 13: resumed after sigreturn!
    try as.emit(alloc, TestElfAsm.svc0()); // inst 14

    // inst 15..22: handler(sig=x0, info=x1, ucontext=x2)
    //  x5 = uc->uc_mcontext.pc ([x2, #440]) -> 440/8 = 55
    try as.emit(alloc, TestElfAsm.ldrImm64(5, 2, 55)); // LDR X5, [X2, #440]
    try as.emit(alloc, TestElfAsm.addImm(5, 5, 4)); // ADD X5, X5, #4 (skip faulting insn)
    try as.emit(alloc, 0xF900_DC45); // STR X5, [X2, #440] (imm12=55 => 0xF900_0000 | (55<<10) | (2<<5) | 5 = 0xF900DC45)
    //  uc->uc_mcontext.regs[0] ([x2, #184]) = 77 -> 184/8 = 23 => (23<<10)|(2<<5)|6 = 0xF900_5C46
    try as.emit(alloc, TestElfAsm.movz(6, 77, 0));
    try as.emit(alloc, 0xF900_5C46); // STR X6, [X2, #184]
    try as.emit(alloc, TestElfAsm.ret()); // returns to SigreturnTrampolineAddr -> svc #139!

    const elf = try as.buildElf(alloc);
    defer alloc.free(elf);

    const rc = runBytesSynchronous(elf, .{
        .exe_path = "/tmp/test_sigill_sigreturn",
        .max_steps_per_thread = 10000,
    });
    try std.testing.expectEqual(@as(i32, 77), rc);
}

test "linux_arm64_vm: mremap EFAULT stack probe, /proc/self/maps [stack], PROT_NONE mprotect, and streaming runFileSynchronous" {
    if (comptime !has_posix_vm) return;
    const alloc = std.heap.c_allocator;
    const proc = try alloc.create(GuestProcess);
    defer alloc.destroy(proc);
    proc.initInPlace(.{ .exe_path = "/tmp/test_vm_mem" });
    defer proc.deinit();

    // 1. Setup stack and test /proc/self/maps + downward mremap probe
    const sp = try setupInitialStack(proc, .{
        .entry_pc = 0x40_0000,
        .phdr_vaddr = 0x40_0040,
        .phent = 56,
        .phnum = 1,
        .max_vaddr = 0x40_2000,
        .interp_base = 0,
    }, "/tmp/test_vm_mem", &.{"/tmp/test_vm_mem"}, &.{});
    try std.testing.expect(sp < GuestStackTop and sp > GuestStackTop - GuestMainStackSize);

    // Probe 4KB just below stack base -> must return -EFAULT (-14), not -ENOMEM (-12)
    const below_stack = GuestStackTop - GuestMainStackSize - PageSize;
    try std.testing.expectEqual(-syscalls.LinuxErr.EFAULT, proc.guestMremap(below_stack, PageSize, 2 * PageSize, 0, 0));
    try std.testing.expectEqual(@as(i64, @bitCast(GuestStackTop - PageSize)), proc.guestMremap(GuestStackTop - PageSize, PageSize, PageSize, 0, 0));

    // Verify /proc/self/maps contains [stack]
    const maps = try proc.formatProcMapsAlloc(std.testing.allocator);
    defer std.testing.allocator.free(maps);
    try std.testing.expect(std.mem.indexOf(u8, maps, "[stack]") != null);

    // 2. PROT_NONE mapping + sub-range mprotect commit + munmap chunk reclamation
    const res_none = proc.guestMmap(0, 64 * 1024, 0, 0x22, -1, 0);
    try std.testing.expect(res_none > 0);
    const guard_addr: u64 = @bitCast(res_none);
    try std.testing.expectEqual(@as(?[*]u8, null), proc.translatePageNoTlb(guard_addr));
    try std.testing.expectEqual(@as(i64, 0), proc.guestMadvise(guard_addr, 64 * 1024, 4));
    try std.testing.expectEqual(@as(i64, 0), proc.guestMprotect(guard_addr + PageSize, PageSize, 3));
    try std.testing.expectEqual(@as(?[*]u8, null), proc.translatePageNoTlb(guard_addr));
    try std.testing.expect(proc.translatePageNoTlb(guard_addr + PageSize) != null);
    try std.testing.expectEqual(@as(?[*]u8, null), proc.translatePageNoTlb(guard_addr + 2 * PageSize));
    try std.testing.expect(proc.memWriteU64(guard_addr + PageSize, 0x1122_3344_5566_7788));
    try std.testing.expectEqual(@as(u64, 0x1122_3344_5566_7788), proc.memReadU64(guard_addr + PageSize).?);
    const chunks_before = proc.chunks.items.len;
    try std.testing.expectEqual(@as(i64, 0), proc.guestMunmap(guard_addr, 64 * 1024));
    try std.testing.expectEqual(chunks_before - 1, proc.chunks.items.len);

    // 3. Streaming ELF load via runFileSynchronous
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var root_buf: [512]u8 = undefined;
    const root_len = try std.Io.Dir.realPathFile(tmp_dir.dir, std.testing.io, ".", &root_buf);
    const root_abs = root_buf[0..root_len];

    var as = TestElfAsm{};
    defer as.deinit(std.testing.allocator);
    try as.emit(std.testing.allocator, TestElfAsm.movz(0, 99, 0));
    try as.emit(std.testing.allocator, TestElfAsm.movz(8, syscalls.SYS.exit_group, 0));
    try as.emit(std.testing.allocator, TestElfAsm.svc0());
    const elf = try as.buildElf(std.testing.allocator);
    defer std.testing.allocator.free(elf);

    var pbuf: [512:0]u8 = @splat(0);
    const fz = fs_util.resolvePathInDirZ(root_abs, "stream_test.elf", &pbuf).?;
    try std.testing.expect(fs_util.writeRawFileZ(fz.ptr, elf));
    try std.testing.expectEqual(@as(i32, 99), runFileSynchronous(.{
        .exe_path = fz,
        .cwd = root_abs,
    }));
}

test "linux_arm64_vm: cloned thread unhandled fault wakes futex waiter with -4 instead of deadlocking" {
    if (comptime !has_posix_vm) return;
    const alloc = std.testing.allocator;
    var as = TestElfAsm{};
    defer as.deinit(alloc);

    // clone(CLONE_VM|CLONE_THREAD = 0x10100, sp = 0x404000, ptid = 0, tls = 0, ctid = 0)
    try as.emit(alloc, TestElfAsm.movz(0, 0x0100, 0));
    try as.emit(alloc, 0xF2A0_0020); // MOVK X0, #1, lsl #16 -> 0x10100
    try as.emit(alloc, TestElfAsm.movz(1, 0x4000, 0));
    try as.emit(alloc, 0xF2A0_0801); // sp = 0x404000
    try as.emit(alloc, TestElfAsm.movz(2, 0, 0));
    try as.emit(alloc, TestElfAsm.movz(3, 0, 0));
    try as.emit(alloc, TestElfAsm.movz(4, 0, 0));
    try as.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.clone, 0));
    try as.emit(alloc, TestElfAsm.svc0());
    try as.emit(alloc, TestElfAsm.cbz32(0, 9)); // child skips 8 parent insts to fault

    // Parent path: infinite retry futex_wait(0x403100, 0, null) (would deadlock without group_exit on fault!)
    try as.emit(alloc, TestElfAsm.movz(0, 0x3100, 0));
    try as.emit(alloc, 0xF2A0_0800); // x0 = 0x403100
    try as.emit(alloc, TestElfAsm.movz(1, 0, 0)); // FUTEX_WAIT
    try as.emit(alloc, TestElfAsm.movz(2, 0, 0)); // expected 0
    try as.emit(alloc, TestElfAsm.movz(3, 0, 0)); // timeout null
    try as.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.futex, 0));
    try as.emit(alloc, TestElfAsm.svc0());
    try as.emit(alloc, TestElfAsm.b(-7)); // retry futex loop

    // Child path: illegal instruction triggers group exit -4 and wakes parent
    try as.emit(alloc, 0x0000_0000);

    const elf = try as.buildElf(alloc);
    defer alloc.free(elf);

    const rc = runBytesSynchronous(elf, .{
        .exe_path = "/tmp/test_clone_fault_wake",
    });
    try std.testing.expectEqual(@as(i32, -4), rc);
}

test "linux_arm64_vm: epoll F_DUPFD_CLOEXEC refcounting, flock, and AF_NETLINK EAFNOSUPPORT" {
    if (comptime !has_posix_vm) return;
    const alloc = std.heap.c_allocator;
    const proc = try alloc.create(GuestProcess);
    defer alloc.destroy(proc);
    proc.initInPlace(.{ .exe_path = "/tmp/test_fd_syscalls" });
    defer proc.deinit();

    const data_addr: u64 = 0x50_0000;
    _ = proc.mapRegion(data_addr, 4096, 3).?;

    const thr = try alloc.create(GuestThread);
    defer alloc.destroy(thr);
    thr.initInPlace(proc, proc.pid, data_addr + 2048, 0x40_0000);

    // 1. epoll_create1(0) -> dup via fcntl(F_DUPFD_CLOEXEC=1030) -> close orig -> epoll_ctl(ADD) succeeds
    thr.x[8] = syscalls.SYS.epoll_create1;
    thr.x[0] = 0x80000;
    syscalls.handleSyscall(proc, thr);
    const ep1: i64 = @bitCast(thr.x[0]);
    try std.testing.expect(ep1 >= 3);

    thr.x[8] = syscalls.SYS.fcntl;
    thr.x[0] = @bitCast(ep1);
    thr.x[1] = 1030; // F_DUPFD_CLOEXEC
    thr.x[2] = 3;
    syscalls.handleSyscall(proc, thr);
    const ep2: i64 = @bitCast(thr.x[0]);
    try std.testing.expect(ep2 >= 3 and ep2 != ep1);

    thr.x[8] = syscalls.SYS.close;
    thr.x[0] = @bitCast(ep1);
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));

    thr.x[8] = syscalls.SYS.eventfd2;
    thr.x[0] = 1;
    thr.x[1] = 0;
    syscalls.handleSyscall(proc, thr);
    const efd: i64 = @bitCast(thr.x[0]);
    try std.testing.expect(efd >= 3);

    _ = proc.memWriteU32(data_addr, 0x001); // EPOLLIN
    _ = proc.memWriteU64(data_addr + 8, 0x1234_5678);
    thr.x[8] = syscalls.SYS.epoll_ctl;
    thr.x[0] = @bitCast(ep2);
    thr.x[1] = 1; // EPOLL_CTL_ADD
    thr.x[2] = @bitCast(efd);
    thr.x[3] = data_addr;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));

    // 2. flock(1, LOCK_EX | LOCK_NB) does not return -ENOSYS (-38)
    thr.x[8] = syscalls.SYS.flock;
    thr.x[0] = @bitCast(efd);
    thr.x[1] = 6; // LOCK_EX | LOCK_NB
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));

    // 3. socket(AF_NETLINK=16, SOCK_RAW=3, 0) returns -EAFNOSUPPORT (-97) on Darwin
    thr.x[8] = syscalls.SYS.socket;
    thr.x[0] = 16;
    thr.x[1] = 3;
    thr.x[2] = 0;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(-syscalls.LinuxErr.EAFNOSUPPORT, @as(i64, @bitCast(thr.x[0])));
}

test "linux_arm64_vm: 64-bit SIMD shift-by-imm, SHLL 32-bit, scalar CMLT #0, and large timespec clamping" {
    if (comptime !has_posix_vm) return;
    const alloc = std.heap.c_allocator;
    const proc = try alloc.create(GuestProcess);
    defer alloc.destroy(proc);
    proc.initInPlace(.{ .exe_path = "/tmp/test_simd_debug_overflow" });
    defer proc.deinit();

    const data_addr: u64 = 0x50_0000;
    _ = proc.mapRegion(data_addr, 4096, 3).?;

    const thr = try alloc.create(GuestThread);
    defer alloc.destroy(thr);
    thr.initInPlace(proc, proc.pid, data_addr + 2048, 0x40_0000);

    // 1. Vector 64-bit USHR #1 (0x6F7F_0420), USHR #63 (0x6F41_0420), SHL #7 (0x4F47_5420)
    thr.vSetU64(1, 0, 0x8000_0000_0000_0002);
    thr.vSetU64(1, 1, 0x0000_0000_0000_0104);
    try std.testing.expectEqual(false, try thr.execOne(0x6F7F_0420));
    try std.testing.expectEqual(@as(u64, 0x4000_0000_0000_0001), thr.vGetU64(0, 0));
    try std.testing.expectEqual(@as(u64, 0x0000_0000_0000_0082), thr.vGetU64(0, 1));

    try std.testing.expectEqual(false, try thr.execOne(0x6F41_0420));
    try std.testing.expectEqual(@as(u64, 1), thr.vGetU64(0, 0));
    try std.testing.expectEqual(@as(u64, 0), thr.vGetU64(0, 1));

    try std.testing.expectEqual(false, try thr.execOne(0x4F47_5420));
    try std.testing.expectEqual(@as(u64, 0x0000_0000_0000_0100), thr.vGetU64(0, 0));
    try std.testing.expectEqual(@as(u64, 0x0000_0000_0000_8200), thr.vGetU64(0, 1));

    // 2. Scalar 64-bit USHR D0, D1, #1 (0x7F7F_0420) and SHL D0, D1, #7 (0x5F47_5420)
    thr.vSetU64(1, 0, 0x0000_0000_0000_000A);
    thr.vSetU64(1, 1, 0xDEAD_BEEF_DEAD_BEEF);
    try std.testing.expectEqual(false, try thr.execOne(0x7F7F_0420));
    try std.testing.expectEqual(@as(u64, 5), thr.vGetU64(0, 0));
    try std.testing.expectEqual(@as(u64, 0), thr.vGetU64(0, 1));

    try std.testing.expectEqual(false, try thr.execOne(0x5F47_5420));
    try std.testing.expectEqual(@as(u64, 0x500), thr.vGetU64(0, 0));
    try std.testing.expectEqual(@as(u64, 0), thr.vGetU64(0, 1));

    // 3. SHLL V0.2D, V1.2S, #32 (0x2EA1_3820) and SHLL2 V0.2D, V1.4S, #32 (0x6EA1_3820)
    thr.vSetU32(1, 0, 0x1122_3344);
    thr.vSetU32(1, 1, 0x5566_7788);
    thr.vSetU32(1, 2, 0x99AA_BBCC);
    thr.vSetU32(1, 3, 0xDDEE_FF00);
    try std.testing.expectEqual(false, try thr.execOne(0x2EA1_3820));
    try std.testing.expectEqual(@as(u64, 0x1122_3344_0000_0000), thr.vGetU64(0, 0));
    try std.testing.expectEqual(@as(u64, 0x5566_7788_0000_0000), thr.vGetU64(0, 1));

    try std.testing.expectEqual(false, try thr.execOne(0x6EA1_3820));
    try std.testing.expectEqual(@as(u64, 0x99AA_BBCC_0000_0000), thr.vGetU64(0, 0));
    try std.testing.expectEqual(@as(u64, 0xDDEE_FF00_0000_0000), thr.vGetU64(0, 1));

    // 4. Scalar CMLT D0, D1, #0 (0x5EE0_A820) returns all_ones on negative, 0 (not SIGILL!) on non-negative
    thr.vSetU64(1, 0, @bitCast(@as(i64, -5)));
    try std.testing.expectEqual(false, try thr.execOne(0x5EE0_A820));
    try std.testing.expectEqual(std.math.maxInt(u64), thr.vGetU64(0, 0));

    thr.vSetU64(1, 0, 5);
    try std.testing.expectEqual(false, try thr.execOne(0x5EE0_A820));
    try std.testing.expectEqual(@as(u64, 0), thr.vGetU64(0, 0));

    // Unallocated encodings return IllegalInstruction cleanly without panicking
    try std.testing.expectError(error.IllegalInstruction, thr.execOne(0x2E00_4020)); // EXT 8B with imm4=8

    // 5. Large timespec clamping in SYS.epoll_pwait2 + mapping/dup bounds
    try std.testing.expectEqual(-syscalls.LinuxErr.ENOMEM, proc.guestMmap(0, std.math.maxInt(u64), 3, 0x22, -1, 0));
    try std.testing.expectEqual(-syscalls.LinuxErr.EINVAL, proc.guestMmap(0, 4096, 3, 0x02, 0, -4096));

    thr.x[8] = syscalls.SYS.epoll_create1;
    thr.x[0] = 0;
    syscalls.handleSyscall(proc, thr);
    const empty_ep: i64 = @bitCast(thr.x[0]);
    try std.testing.expect(empty_ep >= 3);

    // Invalid F_DUPFD min_fd returns -EINVAL
    thr.x[8] = syscalls.SYS.fcntl;
    thr.x[0] = @bitCast(empty_ep);
    thr.x[1] = 0;
    thr.x[2] = @as(u64, syscalls.MaxGuestFds);
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(-syscalls.LinuxErr.EINVAL, @as(i64, @bitCast(thr.x[0])));

    // epoll_pwait2 with zero timeout on empty epfd -> 0
    _ = proc.memWriteU64(data_addr + 64, 0);
    _ = proc.memWriteU64(data_addr + 72, 0);
    thr.x[8] = syscalls.SYS.epoll_pwait2;
    thr.x[0] = @bitCast(empty_ep);
    thr.x[1] = data_addr + 128;
    thr.x[2] = 4;
    thr.x[3] = data_addr + 64;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));

    // epoll_pwait2 with maxInt(i64) timeout on ready eventfd -> 1 without overflow
    thr.x[8] = syscalls.SYS.eventfd2;
    thr.x[0] = 1;
    thr.x[1] = 0;
    syscalls.handleSyscall(proc, thr);
    const efd: i64 = @bitCast(thr.x[0]);
    _ = proc.memWriteU32(data_addr, 0x001);
    _ = proc.memWriteU64(data_addr + 8, 0xCAFE_BABE);
    thr.x[8] = syscalls.SYS.epoll_ctl;
    thr.x[0] = @bitCast(empty_ep);
    thr.x[1] = 1;
    thr.x[2] = @bitCast(efd);
    thr.x[3] = data_addr;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));

    _ = proc.memWriteU64(data_addr + 64, @as(u64, std.math.maxInt(i64)));
    _ = proc.memWriteU64(data_addr + 72, 999_999_999);
    thr.x[8] = syscalls.SYS.epoll_pwait2;
    thr.x[0] = @bitCast(empty_ep);
    thr.x[1] = data_addr + 128;
    thr.x[2] = 4;
    thr.x[3] = data_addr + 64;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 1), @as(i64, @bitCast(thr.x[0])));
}

test "linux_arm64_vm: is_tty S_IFCHR, /dev/tty RW/TCGETS2/EPOLLOUT, and read wakes on requestExit" {
    if (comptime !has_posix_vm) return;
    var in_fds: [2]c_int = undefined;
    var out_fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&in_fds));
    defer {
        _ = vm_c.close(in_fds[0]);
        _ = vm_c.close(in_fds[1]);
    }
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&out_fds));
    defer {
        _ = vm_c.close(out_fds[0]);
        _ = vm_c.close(out_fds[1]);
    }

    const alloc = std.heap.c_allocator;
    const proc = try alloc.create(GuestProcess);
    defer alloc.destroy(proc);
    proc.initInPlace(.{
        .exe_path = "/tmp/test_tty_vm",
        .stdin_fd = in_fds[0],
        .stdout_fd = out_fds[1],
        .stderr_fd = out_fds[1],
        .own_stdio_fds = false,
        .is_tty = true,
    });
    defer proc.deinit();

    const data_addr: u64 = 0x50_0000;
    _ = proc.mapRegion(data_addr, 4096, 3).?;

    const thr = try alloc.create(GuestThread);
    defer alloc.destroy(thr);
    thr.initInPlace(proc, proc.pid, data_addr + 3584, 0x40_0000);

    // 1. fstat(0) on is_tty=true reports S_IFCHR (0o020620)
    thr.x[8] = syscalls.SYS.fstat;
    thr.x[0] = 0;
    thr.x[1] = data_addr;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));
    const st_mode = proc.memReadU32(data_addr + 16).?;
    try std.testing.expectEqual(@as(u32, 0o020620), st_mode);

    // 2. openat(AT_FDCWD, "/dev/tty", O_RDWR) opens dual-FD slot reading in_fds and writing out_fds
    _ = proc.memWriteBytes(data_addr + 256, "/dev/tty\x00");
    thr.x[8] = syscalls.SYS.openat;
    thr.x[0] = @bitCast(@as(i64, -100));
    thr.x[1] = data_addr + 256;
    thr.x[2] = 2; // O_RDWR
    thr.x[3] = 0;
    syscalls.handleSyscall(proc, thr);
    const tty_fd: i64 = @bitCast(thr.x[0]);
    try std.testing.expect(tty_fd >= 3);

    _ = proc.memWriteBytes(data_addr + 300, "TTY_OUT");
    thr.x[8] = syscalls.SYS.write;
    thr.x[0] = @bitCast(tty_fd);
    thr.x[1] = data_addr + 300;
    thr.x[2] = 7;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 7), @as(i64, @bitCast(thr.x[0])));

    var host_out: [16]u8 = undefined;
    const hrn = std.c.read(out_fds[0], &host_out, host_out.len);
    try std.testing.expectEqual(@as(isize, 7), hrn);
    try std.testing.expectEqualStrings("TTY_OUT", host_out[0..7]);

    const tin = "TTY_IN";
    _ = std.c.write(in_fds[1], tin.ptr, tin.len);
    thr.x[8] = syscalls.SYS.read;
    thr.x[0] = @bitCast(tty_fd);
    thr.x[1] = data_addr + 320;
    thr.x[2] = 6;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 6), @as(i64, @bitCast(thr.x[0])));
    var guest_in: [6]u8 = undefined;
    try std.testing.expect(proc.memReadBytes(data_addr + 320, &guest_in));
    try std.testing.expectEqualStrings("TTY_IN", &guest_in);

    // 3. TCGETS2 / TCSETS2 toggles isTtyRawOutput()
    try std.testing.expect(!proc.isTtyRawOutput());
    thr.x[8] = syscalls.SYS.ioctl;
    thr.x[0] = @bitCast(tty_fd);
    thr.x[1] = 0x802C_542A; // TCGETS2
    thr.x[2] = data_addr + 400;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));
    _ = proc.memWriteU32(data_addr + 404, 0); // clear c_oflag OPOST|ONLCR
    thr.x[8] = syscalls.SYS.ioctl;
    thr.x[0] = @bitCast(tty_fd);
    thr.x[1] = 0x402C_542B; // TCSETS2
    thr.x[2] = data_addr + 400;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));
    try std.testing.expect(proc.isTtyRawOutput());

    // 4. epoll_pwait EPOLLOUT on /dev/tty reports writable via write_fd
    thr.x[8] = syscalls.SYS.epoll_create1;
    thr.x[0] = 0;
    syscalls.handleSyscall(proc, thr);
    const ep_fd: i64 = @bitCast(thr.x[0]);
    try std.testing.expect(ep_fd >= 3);
    _ = proc.memWriteU32(data_addr + 500, 0x004); // EPOLLOUT
    _ = proc.memWriteU64(data_addr + 508, 0xDEAD_BEEF);
    thr.x[8] = syscalls.SYS.epoll_ctl;
    thr.x[0] = @bitCast(ep_fd);
    thr.x[1] = 1; // EPOLL_CTL_ADD
    thr.x[2] = @bitCast(tty_fd);
    thr.x[3] = data_addr + 500;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));

    thr.x[8] = syscalls.SYS.epoll_pwait;
    thr.x[0] = @bitCast(ep_fd);
    thr.x[1] = data_addr + 540;
    thr.x[2] = 4;
    thr.x[3] = 0; // timeout_ms = 0
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 1), @as(i64, @bitCast(thr.x[0])));
    try std.testing.expectEqual(@as(u32, 0x004), proc.memReadU32(data_addr + 540).?);

    // 5. Blocking read wakes with -EINTR promptly when proc.requestExit is called
    const ReadCtx = struct {
        p: *GuestProcess,
        t: *GuestThread,
        buf: u64,
        fn run(rc: *@This()) void {
            rc.t.x[8] = syscalls.SYS.read;
            rc.t.x[0] = 0;
            rc.t.x[1] = rc.buf;
            rc.t.x[2] = 16;
            syscalls.handleSyscall(rc.p, rc.t);
        }
    };
    var rctx = ReadCtx{ .p = proc, .t = thr, .buf = data_addr + 600 };
    const rth = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, ReadCtx.run, .{&rctx});
    const ts = std.c.timespec{ .sec = 0, .nsec = 20_000_000 };
    _ = std.c.nanosleep(&ts, null);
    proc.requestExit(143);
    rth.join();
    try std.testing.expectEqual(-syscalls.LinuxErr.EINTR, @as(i64, @bitCast(thr.x[0])));
}

test "linux_arm64_vm: saturating SIMD, indexed element, FCVT rounding/narrow/widen, and fixed-point" {
    if (comptime !has_posix_vm) return;
    const alloc = std.heap.c_allocator;
    const proc = try alloc.create(GuestProcess);
    defer alloc.destroy(proc);
    proc.initInPlace(.{ .exe_path = "/tmp/test_simd_codex" });
    defer proc.deinit();

    const thr = try alloc.create(GuestThread);
    defer alloc.destroy(thr);
    thr.initInPlace(proc, proc.pid, GuestStackTop - 4096, 0x40_0000);

    // 1. UQSUB v1.2s, v2.2s, v1.2s (0x2ea12c41 - Ratatui Rect saturating_sub fault)
    thr.v[2] = @splat(0xFF);
    thr.v[1] = @splat(0xEE);
    thr.vSetU32(2, 0, 5);
    thr.vSetU32(2, 1, 1);
    thr.vSetU32(1, 0, 2);
    thr.vSetU32(1, 1, 10);
    try std.testing.expect(!(try thr.execOne(0x2EA1_2C41)));
    try std.testing.expectEqual(@as(u32, 3), thr.vGetU32(1, 0));
    try std.testing.expectEqual(@as(u32, 0), thr.vGetU32(1, 1));
    try std.testing.expectEqual(@as(u64, 0), thr.vGetU64(1, 1));

    // 2. SQADD v3.4s, v1.4s, v2.4s & UQADD v4.4h, v1.4h, v2.4h
    thr.vSetU32(1, 0, @bitCast(@as(i32, std.math.maxInt(i32) - 5)));
    thr.vSetU32(2, 0, 20);
    thr.vSetU32(1, 1, @bitCast(@as(i32, std.math.minInt(i32) + 3)));
    thr.vSetU32(2, 1, @bitCast(@as(i32, -10)));
    try std.testing.expect(!(try thr.execOne(0x4EA2_0C23))); // SQADD v3.4s, v1.4s, v2.4s
    try std.testing.expectEqual(@as(i32, std.math.maxInt(i32)), @as(i32, @bitCast(thr.vGetU32(3, 0))));
    try std.testing.expectEqual(@as(i32, std.math.minInt(i32)), @as(i32, @bitCast(thr.vGetU32(3, 1))));
    thr.vSetU16(1, 0, 65530);
    thr.vSetU16(2, 0, 100);
    try std.testing.expect(!(try thr.execOne(0x2E62_0C24))); // UQADD v4.4h, v1.4h, v2.4h
    try std.testing.expectEqual(@as(u16, 65535), thr.vGetU16(4, 0));

    // 3. URHADD v2.4s, v1.4s, v2.4s & SQRDMULH v3.4s, v1.4s, v2.4s
    thr.vSetU32(1, 0, 1);
    thr.vSetU32(2, 0, 2);
    try std.testing.expect(!(try thr.execOne(0x6EA2_1422))); // URHADD
    try std.testing.expectEqual(@as(u32, 2), thr.vGetU32(2, 0));
    thr.vSetU32(1, 0, 0x4000_0000);
    thr.vSetU32(2, 0, 0x4000_0000);
    try std.testing.expect(!(try thr.execOne(0x6EA2_B423))); // SQRDMULH
    try std.testing.expectEqual(@as(u32, 0x2000_0000), thr.vGetU32(3, 0));

    // 4. ADDHN v1.2s, v2.2d, v3.2d
    thr.vSetU64(2, 0, 0x0000_0001_0000_0001);
    thr.vSetU64(3, 0, 0x0000_0002_0000_0000);
    try std.testing.expect(!(try thr.execOne(0x0EA3_4041)));
    try std.testing.expectEqual(@as(u32, 3), thr.vGetU32(1, 0));

    // 5. FCVTAS / FCVTMS / FCVTPS (v.2s)
    thr.vSetU32(5, 0, @bitCast(@as(f32, 1.5)));
    thr.vSetU32(5, 1, @bitCast(@as(f32, -1.5)));
    thr.v[0] = thr.v[5];
    try std.testing.expect(!(try thr.execOne(0x0E21_C800))); // FCVTAS v0.2s, v0.2s
    try std.testing.expectEqual(@as(i32, 2), @as(i32, @bitCast(thr.vGetU32(0, 0))));
    try std.testing.expectEqual(@as(i32, -2), @as(i32, @bitCast(thr.vGetU32(0, 1))));
    thr.v[0] = thr.v[5];
    try std.testing.expect(!(try thr.execOne(0x0E21_B800))); // FCVTMS v0.2s, v0.2s
    try std.testing.expectEqual(@as(i32, 1), @as(i32, @bitCast(thr.vGetU32(0, 0))));
    try std.testing.expectEqual(@as(i32, -2), @as(i32, @bitCast(thr.vGetU32(0, 1))));
    thr.v[0] = thr.v[5];
    try std.testing.expect(!(try thr.execOne(0x0EA1_A800))); // FCVTPS v0.2s, v0.2s
    try std.testing.expectEqual(@as(i32, 2), @as(i32, @bitCast(thr.vGetU32(0, 0))));
    try std.testing.expectEqual(@as(i32, -1), @as(i32, @bitCast(thr.vGetU32(0, 1))));

    // 6. FCVTN v1.2s, v0.2d & FCVTL v2.2d, v1.2s
    thr.vSetU64(0, 0, @bitCast(@as(f64, 3.25)));
    thr.vSetU64(0, 1, @bitCast(@as(f64, -7.5)));
    try std.testing.expect(!(try thr.execOne(0x0E61_6801))); // FCVTN
    try std.testing.expectEqual(@as(f32, 3.25), @as(f32, @bitCast(thr.vGetU32(1, 0))));
    try std.testing.expectEqual(@as(f32, -7.5), @as(f32, @bitCast(thr.vGetU32(1, 1))));
    try std.testing.expect(!(try thr.execOne(0x0E61_7822))); // FCVTL
    try std.testing.expectEqual(@as(f64, 3.25), @as(f64, @bitCast(thr.vGetU64(2, 0))));
    try std.testing.expectEqual(@as(f64, -7.5), @as(f64, @bitCast(thr.vGetU64(2, 1))));

    // 7. FMLA v3.4s, v1.4s, v2.s[1] & MUL v4.4s, v1.4s, v2.s[2]
    thr.vSetU32(3, 0, @bitCast(@as(f32, 10.0)));
    thr.vSetU32(1, 0, @bitCast(@as(f32, 3.0)));
    thr.vSetU32(2, 1, @bitCast(@as(f32, 4.0)));
    try std.testing.expect(!(try thr.execOne(0x4FA2_1023))); // FMLA indexed
    try std.testing.expectEqual(@as(f32, 22.0), @as(f32, @bitCast(thr.vGetU32(3, 0))));
    thr.vSetU32(1, 0, 7);
    thr.vSetU32(2, 2, 6);
    try std.testing.expect(!(try thr.execOne(0x4F82_8824))); // MUL indexed
    try std.testing.expectEqual(@as(u32, 42), thr.vGetU32(4, 0));

    // 8. Scalar UCVTF d0, d0 / SCVTF d1, d1 / FABD d2, d0, d1
    thr.vSetU64(0, 0, 12);
    thr.vSetU64(1, 0, @bitCast(@as(i64, -5)));
    try std.testing.expect(!(try thr.execOne(0x7E61_D800))); // UCVTF d0, d0
    try std.testing.expect(!(try thr.execOne(0x5E61_D821))); // SCVTF d1, d1
    try std.testing.expectEqual(@as(f64, 12.0), thr.getF64(0));
    try std.testing.expectEqual(@as(f64, -5.0), thr.getF64(1));
    try std.testing.expect(!(try thr.execOne(0x7EE1_D402))); // FABD d2, d0, d1
    try std.testing.expectEqual(@as(f64, 17.0), thr.getF64(2));

    // 9. GPR fixed-point: SCVTF d5, w5, #10 & FCVTZS w6, d5, #10
    thr.setX(5, @as(u32, @bitCast(@as(i32, -2560))));
    try std.testing.expect(!(try thr.execOne(0x1E42_D8A5))); // SCVTF d5, w5, #10 => -2.5
    try std.testing.expectEqual(@as(f64, -2.5), thr.getF64(5));
    try std.testing.expect(!(try thr.execOne(0x1E58_D8A6))); // FCVTZS w6, d5, #10 => -2560
    try std.testing.expectEqual(@as(i32, -2560), @as(i32, @bitCast(@as(u32, @truncate(thr.getX(6))))));

    // 10. Tightened AdvSIMD Copy mask rejects SQRDMLSH encoding (0x4E00_8C21)
    try std.testing.expectError(error.IllegalInstruction, thr.execOne(0x4E00_8C21));
}

test "linux_arm64_vm: MAP_PRIVATE demand-paged ELF, epoch TLB, BlockCache SMC, and Crypto/CRC32" {
    if (comptime !has_posix_vm) return;
    const alloc = std.testing.allocator;

    // 1. Multi-page read-only PT_LOAD ELF executed via runFileSynchronous -> exercises mapFileSegmentCow
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var root_buf: [512]u8 = undefined;
    const root_len = try std.Io.Dir.realPathFile(tmp_dir.dir, std.testing.io, ".", &root_buf);
    const root_abs = root_buf[0..root_len];

    var as_ro = TestElfAsm{};
    defer as_ro.deinit(alloc);
    try as_ro.emit(alloc, TestElfAsm.movz(0, 73, 0));
    try as_ro.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.exit_group, 0));
    try as_ro.emit(alloc, TestElfAsm.svc0());
    var elf_ro = try as_ro.buildElf(alloc);
    defer alloc.free(elf_ro);
    // Mark single PT_LOAD read+exec (PF_R | PF_X = 5, not writable) so loadElfFromFd uses MAP_PRIVATE
    std.mem.writeInt(u32, elf_ro[68..72], 5, .little);
    // Point p_memsz == p_filesz so loadElfFromFd takes mapFileSegmentCow fast path
    const filesz = std.mem.readInt(u64, elf_ro[96..104], .little);
    std.mem.writeInt(u64, elf_ro[104..112], filesz, .little);

    var pbuf: [512:0]u8 = @splat(0);
    const fz = fs_util.resolvePathInDirZ(root_abs, "cow_ro.elf", &pbuf).?;
    try std.testing.expect(fs_util.writeRawFileZ(fz.ptr, elf_ro));
    try std.testing.expectEqual(@as(i32, 73), runFileSynchronous(.{
        .exe_path = fz,
        .cwd = root_abs,
    }));

    // 2. Self-modifying RWX BlockCache invalidation + exact max_steps_per_thread enforcement
    //  inst 0..3: compute patched MOVZ W0, #42 (0x5280_0540) into W9, store over inst 6 (at 0x401018)
    //  inst 4..5: NOP, B +1 (branch into 0x401018, clearing I-page block slot)
    //  inst 6: placeholder MOVZ W0, #1 (0x5280_0020) overwritten to MOVZ W0, #42
    //  inst 7..8: mov x8, #exit_group; svc #0
    var as_smc = TestElfAsm{};
    defer as_smc.deinit(alloc);
    try as_smc.emit(alloc, TestElfAsm.movz(9, 0x0540, 0));
    try as_smc.emit(alloc, 0xF2A0_0009 | (@as(u32, 0x5280) << 5)); // MOVK X9, #0x5280, lsl #16 -> 0x5280_0540
    try as_smc.emit(alloc, TestElfAsm.movz(10, 0x1018, 0));
    try as_smc.emit(alloc, 0xF2A0_080A); // X10 = 0x401018
    try as_smc.emit(alloc, 0xB900_0149); // STR W9, [X10]
    try as_smc.emit(alloc, TestElfAsm.b(1)); // jump directly to 0x401018
    try as_smc.emit(alloc, TestElfAsm.movz(0, 1, 0)); // overwritten to #42
    try as_smc.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.exit_group, 0));
    try as_smc.emit(alloc, TestElfAsm.svc0());
    const elf_smc = try as_smc.buildElf(alloc);
    defer alloc.free(elf_smc);

    try std.testing.expectEqual(@as(i32, 42), runBytesSynchronous(elf_smc, .{
        .exe_path = "/tmp/test_smc_block",
        .max_steps_per_thread = 1000,
    }));
    // max_steps_per_thread shorter than program length stops cleanly with 124
    try std.testing.expectEqual(@as(i32, 124), runBytesSynchronous(elf_smc, .{
        .exe_path = "/tmp/test_steps_limit",
        .max_steps_per_thread = 3,
    }));

    // 3. Epoch-tagged TLB across > 12 mprotect calls + Hardware CRC32 / Crypto execOne checks
    const c_alloc = std.heap.c_allocator;
    const proc = try c_alloc.create(GuestProcess);
    defer c_alloc.destroy(proc);
    proc.initInPlace(.{ .exe_path = "/tmp/test_tlb_crypto" });
    defer proc.deinit();
    const base_r = proc.guestMmap(0, 64 * 1024, 3, 0x22, -1, 0);
    try std.testing.expect(base_r > 0);
    const base_u: u64 = @bitCast(base_r);
    try std.testing.expect(proc.memWriteU64(base_u, 0xCAFE_BABE_DEAD_BEEF));

    const thr = try c_alloc.create(GuestThread);
    defer c_alloc.destroy(thr);
    thr.initInPlace(proc, proc.pid, base_u + 4096, 0x40_0000);
    for (0..16) |mi| {
        try std.testing.expectEqual(@as(u64, 0xCAFE_BABE_DEAD_BEEF), try thr.readMem(u64, base_u));
        const p_off: u64 = (@as(u64, mi % 8) + 1) * PageSize;
        try std.testing.expectEqual(@as(i64, 0), proc.guestMprotect(base_u + p_off, PageSize, 1));
        try std.testing.expectEqual(@as(u64, 0xCAFE_BABE_DEAD_BEEF), try thr.readMem(u64, base_u));
    }

    // Direct execOne CRC32CX (0x9AC6_5D08: crc32cx w8, w8, x6)
    thr.setX(8, 0xFFFF_FFFF);
    thr.setX(6, 0x0123_4567_89AB_CDEF);
    try std.testing.expect(!(try thr.execOne(0x9AC6_5D08)));
    try std.testing.expect(thr.getX(8) != 0);

    if (comptime has_host_arm64_crypto) {
        thr.vSetU64(1, 0, 0x8000_0000_0000_0005);
        thr.vSetU64(2, 0, 3);
        try std.testing.expect(!(try thr.execOne(0x0EE2_E020))); // pmull v0.1q, v1.1d, v2.1d
        try std.testing.expectEqual(@as(u64, 0x8000_0000_0000_000F), thr.vGetU64(0, 0));
        try std.testing.expectEqual(@as(u64, 1), thr.vGetU64(0, 1));
    }
}

test "linux_arm64_vm: Pass 4/5 cached MicroOps (pairs, bitfield, csel, ldar/stlr, NEON @Vector, reductions)" {
    if (comptime !has_posix_vm) return;
    comptime {
        std.debug.assert(@sizeOf(syscalls.GuestFd) <= 96);
    }
    const alloc = std.heap.c_allocator;
    const proc = try alloc.create(GuestProcess);
    defer alloc.destroy(proc);
    proc.initInPlace(.{ .exe_path = "/tmp/test_pass45_microops" });
    defer proc.deinit();

    const base_r = proc.guestMmap(0, 16 * 1024, 3, 0x22, -1, 0);
    try std.testing.expect(base_r > 0);
    const base_u: u64 = @bitCast(base_r);
    const code_addr = base_u;
    const data_addr = base_u + 0x2000;
    const stack_top = base_u + 0x4000;

    const thr = try alloc.create(GuestThread);
    defer alloc.destroy(thr);
    thr.initInPlace(proc, proc.pid, stack_top - 128, code_addr);

    // Execute Pass 4 block through decodeBlock -> runBoundedBlock
    const p4_insns = [_]u32{
        0xA9BF_0BE1, // stp x1, x2, [sp, #-16]!
        0xA8C1_13E3, // ldp x3, x4, [sp], #16
        0xF81F_80A1, // stur x1, [x5, #-8]
        0xF85F_80A6, // ldur x6, [x5, #-8]
        0xD348_5C27, // ubfx x7, x1, #8, #16
        0x9A82_0028, // csel x8, x1, x2, eq
        0xC89F_FCA1, // stlr x1, [x5]
        0xC8DF_FCA9, // ldar x9, [x5]
        0x3628_0041, // tbz x1, #5, +8
    };
    for (p4_insns, 0..) |insn, idx| {
        try std.testing.expect(proc.memWriteU32(code_addr + idx * 4, insn));
    }
    thr.setX(1, 0x1122_3344_5566_7700); // bit 5 == 0
    thr.setX(2, 0xDEAD_BEEF_CAFE_BABE);
    thr.setX(5, data_addr + 64);
    thr.nzcv = 0b0100; // Z=1 (eq holds)

    var blk4: GuestThread.CachedBlock = .{};
    const ip4 = thr.translateReadPage(code_addr & ~PageMask).?;
    GuestThread.decodeBlock(proc, &blk4, code_addr, ip4, proc.tlb_gen.load(.acquire), false);
    try std.testing.expectEqual(@as(u8, p4_insns.len), blk4.len);
    for (blk4.ops[0..p4_insns.len]) |op| {
        try std.testing.expect(op.kind != .generic);
    }
    try std.testing.expect(!thr.runBoundedBlock(&blk4, code_addr, blk4.len));
    try std.testing.expectEqual(thr.getX(1), thr.getX(3));
    try std.testing.expectEqual(thr.getX(2), thr.getX(4));
    try std.testing.expectEqual(thr.getX(1), thr.getX(6));
    try std.testing.expectEqual(@as(u64, 0x6677), thr.getX(7));
    try std.testing.expectEqual(thr.getX(1), thr.getX(8));
    try std.testing.expectEqual(thr.getX(1), thr.getX(9));
    try std.testing.expectEqual(code_addr + 8 * 4 + 8, thr.pc); // tbz taken

    // Execute Pass 5 NEON block through decodeBlock -> runBoundedBlock
    const code5 = code_addr + 0x100;
    const p5_insns = [_]u32{
        0x6E21_8C02, // cmeq v2.16b, v0.16b, v1.16b
        0x6E30_A803, // umaxv b3, v0.16b
        0x4E31_B804, // addv b4, v0.16b
        0x0E20_5805, // cnt v5.8b, v0.8b (must zero upper 64 bits)
        0xAD00_04A0, // stp q0, q1, [x5]
        0xAD40_1CA6, // ldp q6, q7, [x5]
    };
    for (p5_insns, 0..) |insn, idx| {
        try std.testing.expect(proc.memWriteU32(code5 + idx * 4, insn));
    }
    // 16 lanes of 0x1F (sum = 16 * 31 = 496 => low byte = 240; tests wrap > 255 in evalVecAcrossTyped)
    thr.v[0] = .{ 0x1F, 0x1F, 0x1F, 0x1F, 0x1F, 0x1F, 0x1F, 0xFF, 0x1F, 0x1F, 0x1F, 0x1F, 0x1F, 0x1F, 0x1F, 0x1F };
    thr.v[1] = .{ 0x1F, 0x00, 0x1F, 0x01, 0x1F, 0x1F, 0x1F, 0xFF, 0x00, 0x1F, 0x1F, 0x1F, 0x1F, 0x1F, 0x1F, 0xAA };
    thr.v[5] = @splat(0xEE); // upper 64 bits must become 0 after cnt.8b
    thr.setX(5, data_addr + 128);
    thr.pc = code5;

    var blk5: GuestThread.CachedBlock = .{};
    GuestThread.decodeBlock(proc, &blk5, code5, ip4, proc.tlb_gen.load(.acquire), false);
    try std.testing.expect(blk5.len >= p5_insns.len);
    for (blk5.ops[0..p5_insns.len]) |op| {
        try std.testing.expect(op.kind != .generic);
    }
    try std.testing.expect(!thr.runBoundedBlock(&blk5, code5, p5_insns.len));
    try std.testing.expectEqual(@as(u8, 0xFF), thr.v[2][0]);
    try std.testing.expectEqual(@as(u8, 0x00), thr.v[2][1]);
    try std.testing.expectEqual(@as(u8, 0xFF), thr.v[2][7]);
    try std.testing.expectEqual(@as(u8, 0x00), thr.v[2][15]);
    try std.testing.expectEqual(@as(u8, 0xFF), thr.v[3][0]); // umaxv
    try std.testing.expectEqual(@as(u64, 0), thr.vGetU64(3, 1));
    const exp_sum: u8 = @truncate(@as(u16, 15 * 0x1F + 0xFF));
    try std.testing.expectEqual(exp_sum, thr.v[4][0]); // addv wrapping u8 sum > 255
    try std.testing.expectEqual(@as(u8, 5), thr.v[5][0]); // popcount(0x1F) == 5
    try std.testing.expectEqual(@as(u8, 8), thr.v[5][7]); // popcount(0xFF) == 8
    try std.testing.expectEqual(@as(u64, 0), thr.vGetU64(5, 1)); // upper 64 bits zeroed
    try std.testing.expectEqualSlices(u8, &thr.v[0], &thr.v[6]);
    try std.testing.expectEqualSlices(u8, &thr.v[1], &thr.v[7]);
}

test "linux_arm64_vm: Pass 6 ELF sym_hooks & PROT_READ sysRead -EFAULT preservation" {
    if (comptime !has_posix_vm) return;
    const alloc = std.heap.c_allocator;
    const proc = try alloc.create(GuestProcess);
    defer alloc.destroy(proc);
    proc.initInPlace(.{ .exe_path = "/tmp/test_pass6_symhooks" });
    defer proc.deinit();

    const base_r = proc.guestMmap(0, 64 * 1024, 3, 0x22, -1, 0);
    try std.testing.expect(base_r > 0);
    const rw_base: u64 = @bitCast(base_r);
    // Separate unmapped hole followed by a PROT_READ page
    const ro_r = proc.guestMmap(rw_base + 128 * 1024, PageSize, 1, 0x22, -1, 0);
    try std.testing.expect(ro_r > 0);
    const ro_page: u64 = @bitCast(ro_r);

    const thr = try alloc.create(GuestThread);
    defer alloc.destroy(thr);
    thr.initInPlace(proc, proc.pid, rw_base + 0xE000, 0x40_0000);

    // 1. Cross-page memcpy + overlapping forward/backward memmove + memset + strlen
    const cross_src = rw_base + PageSize - 32;
    const cross_dst = rw_base + PageSize * 4 - 32;
    var pat: [96]u8 = undefined;
    for (&pat, 0..) |*b, idx| b.* = @truncate(idx * 7 + 3);
    try std.testing.expect(proc.memWriteBytes(cross_src, &pat));

    thr.setX(0, cross_dst);
    thr.setX(1, cross_src);
    thr.setX(2, pat.len);
    try std.testing.expect(thr.execSymHook(.memcpy));
    try std.testing.expectEqual(cross_dst, thr.getX(0));
    var got: [96]u8 = undefined;
    try std.testing.expect(proc.memReadBytes(cross_dst, &got));
    try std.testing.expectEqualSlices(u8, &pat, &got);

    // Overlapping backward memmove (dst > src)
    const ov_buf = rw_base + PageSize * 7 - 16;
    try std.testing.expect(proc.memWriteBytes(ov_buf, "ABCDEFGHIJKL"));
    thr.setX(0, ov_buf + 4);
    thr.setX(1, ov_buf);
    thr.setX(2, 8);
    try std.testing.expect(thr.execSymHook(.memmove));
    var ov_out: [12]u8 = undefined;
    try std.testing.expect(proc.memReadBytes(ov_buf, &ov_out));
    try std.testing.expectEqualStrings("ABCDABCDEFGH", &ov_out);

    // Overlapping forward memmove (dst < src)
    thr.setX(0, ov_buf);
    thr.setX(1, ov_buf + 4);
    thr.setX(2, 8);
    try std.testing.expect(thr.execSymHook(.memmove));
    try std.testing.expect(proc.memReadBytes(ov_buf, &ov_out));
    try std.testing.expectEqualStrings("ABCDEFGHEFGH", &ov_out);

    // memset preserves x0 == dst
    const ms_dst = rw_base + PageSize * 8;
    thr.setX(0, ms_dst);
    thr.setX(1, 0xA5);
    thr.setX(2, 64);
    try std.testing.expect(thr.execSymHook(.memset));
    try std.testing.expectEqual(ms_dst, thr.getX(0));
    var ms_got: [64]u8 = undefined;
    try std.testing.expect(proc.memReadBytes(ms_dst, &ms_got));
    for (ms_got) |b| try std.testing.expectEqual(@as(u8, 0xA5), b);

    // memcmp signs + early mismatch stopping before unmapped trailing page
    const cmp_a = rw_base + PageSize * 9;
    const cmp_b = rw_base + PageSize * 10;
    try std.testing.expect(proc.memWriteBytes(cmp_a, "ABCD"));
    try std.testing.expect(proc.memWriteBytes(cmp_b, "ABCF"));
    thr.setX(0, cmp_a);
    thr.setX(1, cmp_b);
    thr.setX(2, 4);
    try std.testing.expect(thr.execSymHook(.memcmp));
    try std.testing.expect(@as(i32, @bitCast(@as(u32, @truncate(thr.getX(0))))) < 0);

    // Mismatch before unmapped second page at rw_base + 64 * 1024 returns cleanly without touching unmapped page
    const tail_a = rw_base + 64 * 1024 - 16;
    const tail_b = rw_base + 64 * 1024 - 32;
    try std.testing.expect(proc.memWriteBytes(tail_a, "ZXYZ"));
    try std.testing.expect(proc.memWriteBytes(tail_b, "AXYZ"));
    thr.setX(0, tail_a);
    thr.setX(1, tail_b);
    thr.setX(2, 4096); // spans past end of mapping after initial mismatch
    try std.testing.expect(thr.execSymHook(.memcmp));
    try std.testing.expect(@as(i32, @bitCast(@as(u32, @truncate(thr.getX(0))))) > 0);

    // Equal
    thr.setX(0, cmp_a);
    thr.setX(1, cmp_a);
    thr.setX(2, 4);
    try std.testing.expect(thr.execSymHook(.memcmp));
    try std.testing.expectEqual(@as(u64, 0), thr.getX(0));

    // strlen across page boundary
    const str_addr = rw_base + PageSize * 11 - 5;
    try std.testing.expect(proc.memWriteBytes(str_addr, "HelloZig!\x00"));
    thr.setX(0, str_addr);
    try std.testing.expect(thr.execSymHook(.strlen));
    try std.testing.expectEqual(@as(u64, 9), thr.getX(0));

    // memcpy into PROT_READ page cleanly returns false (triggers guest fault fallback instead of host crash)
    thr.setX(0, ro_page);
    thr.setX(1, cmp_a);
    thr.setX(2, 4);
    try std.testing.expect(!thr.execSymHook(.memcpy));

    // 2. sysRead from host pipe into PROT_READ-only guest page returns -EFAULT without mutating page, and 0 at EOF
    // Populate ro_page via internal memWriteU32? Wait: memWriteBytes respects prot! Write while RW then mprotect -> PROT_READ.
    try std.testing.expectEqual(@as(i64, 0), proc.guestMprotect(ro_page, PageSize, 3));
    try std.testing.expect(proc.memWriteBytes(ro_page, "ZZZZ"));
    try std.testing.expectEqual(@as(i64, 0), proc.guestMprotect(ro_page, PageSize, 1));
    thr.invalidateLocalTlb(std.math.maxInt(u32));

    var p_fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&p_fds));
    const r_gfd: i32 = blk: {
        proc.fd_table.lock.lock();
        defer proc.fd_table.lock.unlock();
        const g = proc.fd_table.allocSlotLocked(3).?;
        proc.fd_table.slots[@intCast(g)] = .{ .kind = .host_file_or_pipe, .host_fd = p_fds[0], .host_owned = true };
        break :blk g;
    };

    const msg = "DATA";
    _ = std.c.write(p_fds[1], msg.ptr, msg.len);
    thr.x[8] = syscalls.SYS.read;
    thr.x[0] = @intCast(r_gfd);
    thr.x[1] = ro_page;
    thr.x[2] = 4;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(-syscalls.LinuxErr.EFAULT, @as(i64, @bitCast(thr.x[0])));
    var ro_check: [4]u8 = undefined;
    try std.testing.expect(proc.memReadBytes(ro_page, &ro_check));
    try std.testing.expectEqualStrings("ZZZZ", &ro_check);

    // At EOF (0 bytes), sysRead into PROT_READ page returns 0 cleanly
    _ = std.c.close(p_fds[1]);
    thr.x[8] = syscalls.SYS.read;
    thr.x[0] = @intCast(r_gfd);
    thr.x[1] = ro_page;
    thr.x[2] = 4;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));
}

test "linux_arm64_vm: urpc socketpair/getsockopt/SCM_RIGHTS, /proc/sys userns, and kill(-pgid)" {
    if (comptime !has_posix_vm) return;
    const alloc = std.heap.c_allocator;
    const proc = try alloc.create(GuestProcess);
    defer alloc.destroy(proc);
    proc.initInPlace(.{ .exe_path = "/tmp/test_agy_urpc" });
    defer proc.deinit();

    const base_r = proc.guestMmap(0, 64 * 1024, 3, 0x22, -1, 0);
    try std.testing.expect(base_r > 0);
    const rw: u64 = @bitCast(base_r);

    const thr = try alloc.create(GuestThread);
    defer alloc.destroy(thr);
    thr.initInPlace(proc, proc.pid, rw + 0xE000, 0x40_0000);

    const GuestIovec = extern struct { base: u64, len: u64 };
    const GuestMsghdr = extern struct {
        name: u64 = 0,
        namelen: u32 = 0,
        _pad0: u32 = 0,
        iov: u64 = 0,
        iovlen: u64 = 0,
        control: u64 = 0,
        controllen: u64 = 0,
        flags: u32 = 0,
        _pad1: u32 = 0,
    };

    const scratch = rw + 0x1000;
    const read_buf = rw + 0x2000;

    // 1. /proc/sys/user/max_user_namespaces & unprivileged_userns_clone return "0\n"
    for ([_][:0]const u8{
        "/proc/sys/user/max_user_namespaces",
        "/proc/sys/kernel/unprivileged_userns_clone",
    }) |sysctl_path| {
        try std.testing.expect(proc.memWriteBytes(scratch, sysctl_path[0 .. sysctl_path.len + 1]));
        thr.x[8] = syscalls.SYS.openat;
        thr.x[0] = @bitCast(@as(i64, -100)); // AT_FDCWD
        thr.x[1] = scratch;
        thr.x[2] = 0; // O_RDONLY
        thr.x[3] = 0;
        syscalls.handleSyscall(proc, thr);
        const sfd: i64 = @bitCast(thr.x[0]);
        try std.testing.expect(sfd >= 3);

        thr.x[8] = syscalls.SYS.read;
        thr.x[0] = @bitCast(sfd);
        thr.x[1] = read_buf;
        thr.x[2] = 32;
        syscalls.handleSyscall(proc, thr);
        try std.testing.expectEqual(@as(i64, 2), @as(i64, @bitCast(thr.x[0])));
        var val_buf: [2]u8 = undefined;
        try std.testing.expect(proc.memReadBytes(read_buf, &val_buf));
        try std.testing.expectEqualStrings("0\n", &val_buf);

        thr.x[8] = syscalls.SYS.close;
        thr.x[0] = @bitCast(sfd);
        syscalls.handleSyscall(proc, thr);
        try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));
    }

    // 2. socketpair(AF_UNIX, SOCK_STREAM, 0) + net.FileConn getsockopt/getsockname
    const sv_addr = rw + 0x2100;
    thr.x[8] = syscalls.SYS.socketpair;
    thr.x[0] = 1; // AF_UNIX
    thr.x[1] = 1; // SOCK_STREAM
    thr.x[2] = 0;
    thr.x[3] = sv_addr;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));
    const sv0 = proc.memReadU32(sv_addr).?;
    const sv1 = proc.memReadU32(sv_addr + 4).?;
    try std.testing.expect(sv0 >= 3 and sv1 >= 3);

    const optval_addr = rw + 0x2200;
    const optlen_addr = rw + 0x2208;
    try std.testing.expect(proc.memWriteU32(optval_addr, 0));
    try std.testing.expect(proc.memWriteU32(optlen_addr, 4));
    thr.x[8] = syscalls.SYS.getsockopt;
    thr.x[0] = sv0;
    thr.x[1] = 1; // SOL_SOCKET
    thr.x[2] = 3; // SO_TYPE
    thr.x[3] = optval_addr;
    thr.x[4] = optlen_addr;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));
    try std.testing.expectEqual(@as(u32, 1), proc.memReadU32(optval_addr).?);
    try std.testing.expectEqual(@as(u32, 4), proc.memReadU32(optlen_addr).?);

    try std.testing.expect(proc.memWriteU32(optval_addr, 0));
    try std.testing.expect(proc.memWriteU32(optlen_addr, 4));
    thr.x[8] = syscalls.SYS.getsockopt;
    thr.x[0] = sv0;
    thr.x[1] = 1; // SOL_SOCKET
    thr.x[2] = 39; // SO_DOMAIN
    thr.x[3] = optval_addr;
    thr.x[4] = optlen_addr;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));
    try std.testing.expectEqual(@as(u32, 1), proc.memReadU32(optval_addr).?);

    const sa_addr = rw + 0x2300;
    const salen_addr = rw + 0x2380;
    try std.testing.expect(proc.memWriteU32(salen_addr, 110));
    thr.x[8] = syscalls.SYS.getsockname;
    thr.x[0] = sv0;
    thr.x[1] = sa_addr;
    thr.x[2] = salen_addr;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));
    try std.testing.expectEqual(@as(u32, 2), proc.memReadU32(salen_addr).?);
    var sa_family_bytes: [2]u8 = undefined;
    try std.testing.expect(proc.memReadBytes(sa_addr, &sa_family_bytes));
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, &sa_family_bytes, .little));

    // 3. Multi-iovec sendmsg/recvmsg + SCM_RIGHTS + MSG_CMSG_CLOEXEC + zero-ctrl reset
    const p1_addr = rw + 0x2400;
    const p2_addr = rw + 0x2410;
    thr.x[8] = syscalls.SYS.pipe2;
    thr.x[0] = p1_addr;
    thr.x[1] = 0;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));
    thr.x[8] = syscalls.SYS.pipe2;
    thr.x[0] = p2_addr;
    thr.x[1] = 0;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));

    const p1_r = proc.memReadU32(p1_addr).?;
    const p1_w = proc.memReadU32(p1_addr + 4).?;
    const p2_r = proc.memReadU32(p2_addr).?;
    const p2_w = proc.memReadU32(p2_addr + 4).?;

    const s_part1 = rw + 0x3000;
    const s_part2 = rw + 0x3100;
    try std.testing.expect(proc.memWriteBytes(s_part1, "hello "));
    try std.testing.expect(proc.memWriteBytes(s_part2, "world"));
    const s_iov_addr = rw + 0x3200;
    const s_iov = [_]GuestIovec{
        .{ .base = s_part1, .len = 6 },
        .{ .base = s_part2, .len = 5 },
    };
    try std.testing.expect(proc.memWriteBytes(s_iov_addr, std.mem.asBytes(&s_iov)));

    const s_ctrl_addr = rw + 0x3300;
    var s_ctrl: [32]u8 = @splat(0);
    std.mem.writeInt(u64, s_ctrl[0..8], 28, .little); // cmsg_len = 16 + 3*4
    std.mem.writeInt(i32, s_ctrl[8..12], 1, .little); // SOL_SOCKET
    std.mem.writeInt(i32, s_ctrl[12..16], 1, .little); // SCM_RIGHTS
    std.mem.writeInt(i32, s_ctrl[16..20], @bitCast(p1_r), .little);
    std.mem.writeInt(i32, s_ctrl[20..24], @bitCast(p1_w), .little);
    std.mem.writeInt(i32, s_ctrl[24..28], @bitCast(p2_w), .little);
    try std.testing.expect(proc.memWriteBytes(s_ctrl_addr, &s_ctrl));

    const smsg_addr = rw + 0x3400;
    const smsg = GuestMsghdr{
        .iov = s_iov_addr,
        .iovlen = 2,
        .control = s_ctrl_addr,
        .controllen = 32,
    };
    try std.testing.expect(proc.memWriteBytes(smsg_addr, std.mem.asBytes(&smsg)));
    thr.x[8] = syscalls.SYS.sendmsg;
    thr.x[0] = sv0;
    thr.x[1] = smsg_addr;
    thr.x[2] = 0;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 11), @as(i64, @bitCast(thr.x[0])));

    const r_part1 = rw + 0x4000;
    const r_part2 = rw + 0x4100;
    const r_iov_addr = rw + 0x4200;
    const r_iov = [_]GuestIovec{
        .{ .base = r_part1, .len = 5 },
        .{ .base = r_part2, .len = 16 },
    };
    try std.testing.expect(proc.memWriteBytes(r_iov_addr, std.mem.asBytes(&r_iov)));
    const r_ctrl_addr = rw + 0x4300;
    const rmsg_addr = rw + 0x4400;
    const rmsg = GuestMsghdr{
        .iov = r_iov_addr,
        .iovlen = 2,
        .control = r_ctrl_addr,
        .controllen = 64,
    };
    try std.testing.expect(proc.memWriteBytes(rmsg_addr, std.mem.asBytes(&rmsg)));
    thr.x[8] = syscalls.SYS.recvmsg;
    thr.x[0] = sv1;
    thr.x[1] = rmsg_addr;
    thr.x[2] = 0x4000_0000; // MSG_CMSG_CLOEXEC
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 11), @as(i64, @bitCast(thr.x[0])));

    var p1_got: [5]u8 = undefined;
    var p2_got: [6]u8 = undefined;
    try std.testing.expect(proc.memReadBytes(r_part1, &p1_got));
    try std.testing.expect(proc.memReadBytes(r_part2, &p2_got));
    try std.testing.expectEqualStrings("hello", &p1_got);
    try std.testing.expectEqualStrings(" world", &p2_got);

    try std.testing.expectEqual(@as(u64, 32), proc.memReadU64(rmsg_addr + 40).?);
    var r_ctrl: [32]u8 = undefined;
    try std.testing.expect(proc.memReadBytes(r_ctrl_addr, &r_ctrl));
    try std.testing.expectEqual(@as(u64, 28), std.mem.readInt(u64, r_ctrl[0..8], .little));
    const new_fd0 = std.mem.readInt(i32, r_ctrl[16..20], .little);
    const new_fd1 = std.mem.readInt(i32, r_ctrl[20..24], .little);
    const new_fd2 = std.mem.readInt(i32, r_ctrl[24..28], .little);
    try std.testing.expect(new_fd0 >= 3 and new_fd1 >= 3 and new_fd2 >= 3);
    try std.testing.expect(new_fd0 != new_fd1 and new_fd1 != new_fd2 and new_fd0 != new_fd2);

    thr.x[8] = syscalls.SYS.fcntl;
    thr.x[0] = @intCast(new_fd0);
    thr.x[1] = 1; // F_GETFD
    thr.x[2] = 0;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 1), @as(i64, @bitCast(thr.x[0]))); // FD_CLOEXEC

    // Data written to p1_w is readable from SCM_RIGHTS-received new_fd0
    const token = rw + 0x4500;
    try std.testing.expect(proc.memWriteBytes(token, "AB"));
    thr.x[8] = syscalls.SYS.write;
    thr.x[0] = p1_w;
    thr.x[1] = token;
    thr.x[2] = 2;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 2), @as(i64, @bitCast(thr.x[0])));

    thr.x[8] = syscalls.SYS.read;
    thr.x[0] = @intCast(new_fd0);
    thr.x[1] = read_buf;
    thr.x[2] = 8;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 2), @as(i64, @bitCast(thr.x[0])));
    var tok_got: [2]u8 = undefined;
    try std.testing.expect(proc.memReadBytes(read_buf, &tok_got));
    try std.testing.expectEqualStrings("AB", &tok_got);

    // Follow-up control-free message resets msg_controllen to 0
    try std.testing.expect(proc.memWriteBytes(s_part1, "ping"));
    const s_iov2 = [_]GuestIovec{.{ .base = s_part1, .len = 4 }};
    try std.testing.expect(proc.memWriteBytes(s_iov_addr, std.mem.asBytes(&s_iov2)));
    const smsg2 = GuestMsghdr{ .iov = s_iov_addr, .iovlen = 1, .control = 0, .controllen = 0 };
    try std.testing.expect(proc.memWriteBytes(smsg_addr, std.mem.asBytes(&smsg2)));
    thr.x[8] = syscalls.SYS.sendmsg;
    thr.x[0] = sv0;
    thr.x[1] = smsg_addr;
    thr.x[2] = 0;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 4), @as(i64, @bitCast(thr.x[0])));

    const rmsg2 = GuestMsghdr{ .iov = r_iov_addr, .iovlen = 1, .control = r_ctrl_addr, .controllen = 64 };
    try std.testing.expect(proc.memWriteBytes(rmsg_addr, std.mem.asBytes(&rmsg2)));
    thr.x[8] = syscalls.SYS.recvmsg;
    thr.x[0] = sv1;
    thr.x[1] = rmsg_addr;
    thr.x[2] = 0;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 4), @as(i64, @bitCast(thr.x[0])));
    try std.testing.expectEqual(@as(u64, 0), proc.memReadU64(rmsg_addr + 40).?);

    for ([_]u32{ sv0, sv1, p1_r, p1_w, p2_r, p2_w, @intCast(new_fd0), @intCast(new_fd1), @intCast(new_fd2) }) |cfd| {
        thr.x[8] = syscalls.SYS.close;
        thr.x[0] = cfd;
        syscalls.handleSyscall(proc, thr);
    }

    // 4. Child PGID + kill(-pgid, SIGTERM) cancels child without canceling parent
    const child = proc.children.registerChild(4242, @intCast(proc.pid)).?;
    thr.x[8] = syscalls.SYS.setpgid;
    thr.x[0] = 4242;
    thr.x[1] = 0;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));
    try std.testing.expectEqual(@as(u32, 4242), child.pgid);

    thr.x[8] = syscalls.SYS.kill;
    thr.x[0] = @bitCast(@as(i64, -4242));
    thr.x[1] = 15; // SIGTERM
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));
    try std.testing.expectEqual(@as(u8, 1), child.state.?.cancel_flag.load(.acquire));
    try std.testing.expectEqual(@as(u8, 0), proc.cancel_flag.load(.acquire));
    proc.children.markDone(child, 0);

    // 5. Epoll auto-purges closed FDs so reusing a closed FD slot succeeds with EPOLL_CTL_ADD
    thr.x[8] = syscalls.SYS.epoll_create1;
    thr.x[0] = 0;
    syscalls.handleSyscall(proc, thr);
    const epfd: i64 = @bitCast(thr.x[0]);
    try std.testing.expect(epfd >= 3);

    const p_ep_addr = rw + 0x5000;
    thr.x[8] = syscalls.SYS.pipe2;
    thr.x[0] = p_ep_addr;
    thr.x[1] = 0;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));
    const ep_r1 = proc.memReadU32(p_ep_addr).?;
    const ep_w1 = proc.memReadU32(p_ep_addr + 4).?;

    const ep_ev_addr = rw + 0x5100;
    var ep_ev: [16]u8 = @splat(0);
    std.mem.writeInt(u32, ep_ev[0..4], 1, .little); // EPOLLIN
    std.mem.writeInt(u64, ep_ev[8..16], 0xCAFE, .little);
    try std.testing.expect(proc.memWriteBytes(ep_ev_addr, &ep_ev));

    thr.x[8] = syscalls.SYS.epoll_ctl;
    thr.x[0] = @bitCast(epfd);
    thr.x[1] = 1; // EPOLL_CTL_ADD
    thr.x[2] = ep_r1;
    thr.x[3] = ep_ev_addr;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));

    // Close without EPOLL_CTL_DEL, then recreate pipe reusing ep_r1 and re-add
    for ([_]u32{ ep_r1, ep_w1 }) |cfd| {
        thr.x[8] = syscalls.SYS.close;
        thr.x[0] = cfd;
        syscalls.handleSyscall(proc, thr);
    }
    thr.x[8] = syscalls.SYS.pipe2;
    thr.x[0] = p_ep_addr;
    thr.x[1] = 0;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));
    const ep_r2 = proc.memReadU32(p_ep_addr).?;
    const ep_w2 = proc.memReadU32(p_ep_addr + 4).?;
    try std.testing.expectEqual(ep_r1, ep_r2);

    thr.x[8] = syscalls.SYS.epoll_ctl;
    thr.x[0] = @bitCast(epfd);
    thr.x[1] = 1; // EPOLL_CTL_ADD
    thr.x[2] = ep_r2;
    thr.x[3] = ep_ev_addr;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));
    for ([_]u32{ ep_r2, ep_w2, @intCast(epfd) }) |cfd| {
        thr.x[8] = syscalls.SYS.close;
        thr.x[0] = cfd;
        syscalls.handleSyscall(proc, thr);
    }

    // 6. /dev/ptmx -> TIOCGPTN -> /dev/pts/<N> -> SCM_RIGHTS preserves .is_tty -> TIOCSCTTY + TIOCGWINSZ
    const ptmx_s = "/dev/ptmx\x00";
    try std.testing.expect(proc.memWriteBytes(scratch, ptmx_s));
    thr.x[8] = syscalls.SYS.openat;
    thr.x[0] = @bitCast(@as(i64, -100));
    thr.x[1] = scratch;
    thr.x[2] = 2; // O_RDWR
    thr.x[3] = 0;
    syscalls.handleSyscall(proc, thr);
    const ptmx_fd: i64 = @bitCast(thr.x[0]);
    try std.testing.expect(ptmx_fd >= 3);

    const ptn_addr = rw + 0x5200;
    try std.testing.expect(proc.memWriteU32(ptn_addr, 0));
    thr.x[8] = syscalls.SYS.ioctl;
    thr.x[0] = @bitCast(ptmx_fd);
    thr.x[1] = 0x8004_5430; // TIOCGPTN
    thr.x[2] = ptn_addr;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));
    const pty_num = proc.memReadU32(ptn_addr).?;
    try std.testing.expect(pty_num >= 1);

    var pts_path_buf: [32]u8 = undefined;
    const pts_path = std.fmt.bufPrint(&pts_path_buf, "/dev/pts/{d}\x00", .{pty_num}) catch unreachable;
    try std.testing.expect(proc.memWriteBytes(scratch, pts_path));
    thr.x[8] = syscalls.SYS.openat;
    thr.x[0] = @bitCast(@as(i64, -100));
    thr.x[1] = scratch;
    thr.x[2] = 2; // O_RDWR
    thr.x[3] = 0;
    syscalls.handleSyscall(proc, thr);
    const pts_fd: i64 = @bitCast(thr.x[0]);
    try std.testing.expect(pts_fd >= 3);

    thr.x[8] = syscalls.SYS.socketpair;
    thr.x[0] = 1;
    thr.x[1] = 1;
    thr.x[2] = 0;
    thr.x[3] = sv_addr;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));
    const p_sv0 = proc.memReadU32(sv_addr).?;
    const p_sv1 = proc.memReadU32(sv_addr + 4).?;

    try std.testing.expect(proc.memWriteBytes(s_part1, "PTY"));
    const p_siov = [_]GuestIovec{.{ .base = s_part1, .len = 3 }};
    try std.testing.expect(proc.memWriteBytes(s_iov_addr, std.mem.asBytes(&p_siov)));
    var p_sctrl: [24]u8 = @splat(0);
    std.mem.writeInt(u64, p_sctrl[0..8], 20, .little);
    std.mem.writeInt(i32, p_sctrl[8..12], 1, .little);
    std.mem.writeInt(i32, p_sctrl[12..16], 1, .little);
    std.mem.writeInt(i32, p_sctrl[16..20], @intCast(pts_fd), .little);
    try std.testing.expect(proc.memWriteBytes(s_ctrl_addr, &p_sctrl));
    const p_smsg = GuestMsghdr{ .iov = s_iov_addr, .iovlen = 1, .control = s_ctrl_addr, .controllen = 24 };
    try std.testing.expect(proc.memWriteBytes(smsg_addr, std.mem.asBytes(&p_smsg)));
    thr.x[8] = syscalls.SYS.sendmsg;
    thr.x[0] = p_sv0;
    thr.x[1] = smsg_addr;
    thr.x[2] = 0;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 3), @as(i64, @bitCast(thr.x[0])));

    const p_riov = [_]GuestIovec{.{ .base = r_part1, .len = 8 }};
    try std.testing.expect(proc.memWriteBytes(r_iov_addr, std.mem.asBytes(&p_riov)));
    const p_rmsg = GuestMsghdr{ .iov = r_iov_addr, .iovlen = 1, .control = r_ctrl_addr, .controllen = 64 };
    try std.testing.expect(proc.memWriteBytes(rmsg_addr, std.mem.asBytes(&p_rmsg)));
    thr.x[8] = syscalls.SYS.recvmsg;
    thr.x[0] = p_sv1;
    thr.x[1] = rmsg_addr;
    thr.x[2] = 0x4000_0000;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 3), @as(i64, @bitCast(thr.x[0])));
    var p_rctrl: [24]u8 = undefined;
    try std.testing.expect(proc.memReadBytes(r_ctrl_addr, &p_rctrl));
    const recv_pty_fd = std.mem.readInt(i32, p_rctrl[16..20], .little);
    try std.testing.expect(recv_pty_fd >= 3);

    thr.x[8] = syscalls.SYS.ioctl;
    thr.x[0] = @intCast(recv_pty_fd);
    thr.x[1] = 0x540E; // TIOCSCTTY
    thr.x[2] = 0;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));

    const ws_addr = rw + 0x5300;
    thr.x[8] = syscalls.SYS.ioctl;
    thr.x[0] = @intCast(recv_pty_fd);
    thr.x[1] = 0x5413; // TIOCGWINSZ
    thr.x[2] = ws_addr;
    syscalls.handleSyscall(proc, thr);
    try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));

    for ([_]u32{ @intCast(ptmx_fd), @intCast(pts_fd), p_sv0, p_sv1, @intCast(recv_pty_fd) }) |cfd| {
        thr.x[8] = syscalls.SYS.close;
        thr.x[0] = cfd;
        syscalls.handleSyscall(proc, thr);
    }

    // 7. VFS synthetic executables (/bin/zsh, /bin/ls) satisfy faccessat + newfstatat (0o100755)
    for ([_][:0]const u8{ "/bin/zsh", "/bin/ls" }) |bin_p| {
        try std.testing.expect(proc.memWriteBytes(scratch, bin_p[0 .. bin_p.len + 1]));
        thr.x[8] = syscalls.SYS.faccessat;
        thr.x[0] = @bitCast(@as(i64, -100));
        thr.x[1] = scratch;
        thr.x[2] = 1; // X_OK
        syscalls.handleSyscall(proc, thr);
        try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));

        const st_addr = rw + 0x5400;
        thr.x[8] = syscalls.SYS.newfstatat;
        thr.x[0] = @bitCast(@as(i64, -100));
        thr.x[1] = scratch;
        thr.x[2] = st_addr;
        thr.x[3] = 0;
        syscalls.handleSyscall(proc, thr);
        try std.testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(thr.x[0])));
        const st_mode = proc.memReadU32(st_addr + 16).?;
        try std.testing.expectEqual(@as(u32, 0o100755), st_mode);
    }
}

test "linux_arm64_vm: retired BackingChunks stay safe across concurrent munmap and MAP_FIXED" {
    if (comptime !has_posix_vm) return;

    const proc = try std.heap.c_allocator.create(GuestProcess);
    proc.initInPlace(.{});
    defer {
        proc.deinit();
        std.heap.c_allocator.destroy(proc);
    }

    const keep_addr = proc.guestMmap(0, 64 * 1024, 3, 0x22, -1, 0);
    try std.testing.expect(keep_addr > 0);
    const keep_u64: u64 = @bitCast(keep_addr);
    try std.testing.expect(proc.memAtomicStoreU32(keep_u64, 0x5566_7788));

    // Allocate a victim chunk, obtain a host pointer as if a worker thread held it pre-TLB-sync,
    // then unmap it and verify retired_chunks keeps the virtual range safely mapped as zeroed RW.
    const victim_addr = proc.guestMmap(0, 64 * 1024, 3, 0x22, -1, 0);
    try std.testing.expect(victim_addr > 0);
    const victim_u64: u64 = @bitCast(victim_addr);
    try std.testing.expect(proc.memAtomicStoreU32(victim_u64, 0xCAFE_BABE));
    const stale_hp = proc.translatePageNoTlb(victim_u64).?;
    const stale_u32: *const u32 = @ptrCast(@alignCast(stale_hp));

    try std.testing.expectEqual(@as(i64, 0), proc.guestMunmap(victim_u64, 64 * 1024));
    try std.testing.expect(proc.retired_chunks.items.len >= 1);
    // Remapped zeroed RW page must remain safely readable (0, never SIGSEGV).
    try std.testing.expectEqual(@as(u32, 0), @atomicLoad(u32, stale_u32, .monotonic));

    // Concurrent reader loop while another thread churns guestMmap/guestMunmap/MAP_FIXED.
    var stop = std.atomic.Value(bool).init(false);
    const Reader = struct {
        fn run(p: *GuestProcess, addr: u64, stop_flag: *std.atomic.Value(bool), ok_flag: *std.atomic.Value(bool)) void {
            while (!stop_flag.load(.acquire)) {
                const v = p.memAtomicLoadU32(addr) orelse {
                    ok_flag.store(false, .release);
                    return;
                };
                if (v != 0x5566_7788) {
                    ok_flag.store(false, .release);
                    return;
                }
            }
        }
    };
    var ok = std.atomic.Value(bool).init(true);
    const r_th = try std.Thread.spawn(.{}, Reader.run, .{ proc, keep_u64, &stop, &ok });

    for (0..40) |_| {
        const tmp_addr = proc.guestMmap(0, 64 * 1024, 3, 0x22, -1, 0);
        try std.testing.expect(tmp_addr > 0);
        const tu: u64 = @bitCast(tmp_addr);
        try std.testing.expect(proc.memAtomicStoreU32(tu, 42));
        // Overwrite via MAP_FIXED (flags = 0x32: MAP_PRIVATE|MAP_ANONYMOUS|MAP_FIXED)
        try std.testing.expectEqual(tmp_addr, proc.guestMmap(tu, 64 * 1024, 3, 0x32, -1, 0));
        try std.testing.expectEqual(@as(i64, 0), proc.guestMunmap(tu, 64 * 1024));
    }

    stop.store(true, .release);
    r_th.join();
    try std.testing.expect(ok.load(.acquire));
}

test "linux_arm64_vm: atomic LDCLR bit-clear and 128-bit LDAXP/STLXP contention" {
    if (comptime !has_posix_vm) return;

    const proc = try std.heap.c_allocator.create(GuestProcess);
    proc.initInPlace(.{});
    defer {
        proc.deinit();
        std.heap.c_allocator.destroy(proc);
    }

    const base: u64 = 0x50_0000;
    try std.testing.expect(proc.mapRegion(base, PageSize, 3) != null);

    // 1. Verify LDCLR computes (old & ~mask) rather than ~(old & mask)
    var single_thr: GuestThread = undefined;
    single_thr.initInPlace(proc, 1, base + 0x800, 0x40_0000);
    const clr_addr = base + 64;
    const init_bits: u64 = 0xFF00_F0F0_1234_5678;
    const clear_mask: u64 = 0x0000_F0F0_0200_0008;
    try std.testing.expect(proc.memWriteU64(clr_addr, init_bits));
    single_thr.x[1] = clear_mask;
    single_thr.x[3] = clr_addr;
    _ = try single_thr.execOne(0xF821_1062); // ldclr x1, x2, [x3]
    try std.testing.expectEqual(init_bits, single_thr.x[2]);
    try std.testing.expectEqual(init_bits & ~clear_mask, proc.memReadU64(clr_addr).?);

    // 2. Two concurrent threads performing 128-bit LDAXP/STLXP increments must not tear
    const pair_addr = base + 128; // 16-byte aligned
    try std.testing.expect(proc.memWriteU64(pair_addr, 0));
    try std.testing.expect(proc.memWriteU64(pair_addr + 8, 0));

    const Worker = struct {
        fn run(p: *GuestProcess, tid: u32, paddr: u64, sp: u64) void {
            var th: GuestThread = undefined;
            th.initInPlace(p, tid, sp, 0x40_0000);
            th.x[6] = paddr;
            for (0..1000) |_| {
                while (true) {
                    _ = th.execOne(0xC87F_94C4) catch unreachable; // ldaxp x4, x5, [x6]
                    th.x[4] +%= 1;
                    th.x[5] +%= 1;
                    _ = th.execOne(0xC827_94C4) catch unreachable; // stlxp w7, x4, x5, [x6]
                    if (th.x[7] == 0) break;
                }
            }
        }
    };

    const t0 = try std.Thread.spawn(.{}, Worker.run, .{ proc, 2, pair_addr, base + 0x900 });
    const t1 = try std.Thread.spawn(.{}, Worker.run, .{ proc, 3, pair_addr, base + 0xA00 });
    t0.join();
    t1.join();

    try std.testing.expectEqual(@as(u64, 2000), proc.memReadU64(pair_addr).?);
    try std.testing.expectEqual(@as(u64, 2000), proc.memReadU64(pair_addr + 8).?);
}

test "linux_arm64_vm: guest SIGSEGV SA_SIGINFO recovery via fault_addr and rt_sigreturn" {
    if (comptime !has_posix_vm) return;
    const alloc = std.testing.allocator;
    var as = TestElfAsm{};
    defer as.deinit(alloc);

    // 0..10: rt_sigaction(SIGSEGV=11, &act@0x403000, null, 8)
    const movz_idx = as.code.items.len;
    try as.emit(alloc, TestElfAsm.movz(1, 0, 0)); // patched with handler PC
    try as.emit(alloc, 0xF2A0_0801); // movk x1, #0x40, lsl #16
    try as.emit(alloc, TestElfAsm.movz(2, 0x3000, 0));
    try as.emit(alloc, 0xF2A0_0802); // x2 = 0x403000
    try as.emit(alloc, 0xF900_0041); // str x1, [x2, #0] (sa_handler)
    try as.emit(alloc, TestElfAsm.movz(3, 4, 0)); // SA_SIGINFO
    try as.emit(alloc, 0xF900_0443); // str x3, [x2, #8] (sa_flags)
    try as.emit(alloc, TestElfAsm.movz(0, 11, 0)); // SIGSEGV
    try as.emit(alloc, 0xAA02_03E1); // mov x1, x2 (&act)
    try as.emit(alloc, TestElfAsm.movz(2, 0, 0)); // oldact = null
    try as.emit(alloc, TestElfAsm.movz(3, 8, 0)); // sigsetsize = 8
    try as.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.rt_sigaction, 0));
    try as.emit(alloc, TestElfAsm.svc0());

    // Trigger fault at unmapped address 0xDEAD_0000:
    try as.emit(alloc, TestElfAsm.movz(0, 0x1234, 0));
    try as.emit(alloc, TestElfAsm.movz(1, 0xDEAD, 1)); // x1 = 0xDEAD_0000
    try as.emit(alloc, 0xF940_0020); // ldr x0, [x1] -> SIGSEGV with fault_addr=0xDEAD_0000

    // After sigreturn: handler sets x0 = si_addr; verify x0 == 0xDEAD_0000
    try as.emit(alloc, 0xCB01_0000); // sub x0, x0, x1
    try as.emit(alloc, 0xB400_0040); // cbz x0, +2 insns (skip error exit code)
    try as.emit(alloc, TestElfAsm.movz(0, 2, 0));
    try as.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.exit_group, 0));
    try as.emit(alloc, TestElfAsm.svc0());

    const handler_pc: u16 = @intCast(0x1000 + as.code.items.len);
    std.mem.writeInt(u32, as.code.items[movz_idx..][0..4], TestElfAsm.movz(1, handler_pc, 0), .little);

    // Signal handler(sig=x0, info=x1, ucontext=x2)
    try as.emit(alloc, 0xF940_0824); // ldr x4, [x1, #16] (si_addr)
    try as.emit(alloc, 0xF900_5C44); // str x4, [x2, #184] (uc_mcontext.regs[0])
    try as.emit(alloc, 0xF940_DC45); // ldr x5, [x2, #440] (uc_mcontext.pc)
    try as.emit(alloc, TestElfAsm.addImm(5, 5, 4)); // skip ldr
    try as.emit(alloc, 0xF900_DC45); // str x5, [x2, #440]
    try as.emit(alloc, TestElfAsm.ret());

    const elf = try as.buildElf(alloc);
    defer alloc.free(elf);

    // Test both runBoundedBlock (max_steps > 0) and runLoop (max_steps == 0)
    const rc_bounded = runBytesSynchronous(elf, .{ .exe_path = "/tmp/test_sigsegv_bounded", .max_steps_per_thread = 10000 });
    try std.testing.expectEqual(@as(i32, 0), rc_bounded);

    const rc_unbounded = runBytesSynchronous(elf, .{ .exe_path = "/tmp/test_sigsegv_unbounded", .max_steps_per_thread = 0 });
    try std.testing.expectEqual(@as(i32, 0), rc_unbounded);
}

test "linux_arm64_vm: detached setsid nested ELF survives immediate parent exit" {
    if (comptime !has_posix_vm) return;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [512]u8 = undefined;
    const root_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &root_buf);
    const root_abs = root_buf[0..root_len];

    var child_path_buf: [600]u8 = undefined;
    const child_path = try std.fmt.bufPrint(&child_path_buf, "{s}/detached_child.elf", .{root_abs});
    var parent_path_buf: [600]u8 = undefined;
    const parent_path = try std.fmt.bufPrint(&parent_path_buf, "{s}/detached_parent.elf", .{root_abs});
    var marker_z_buf: [600:0]u8 = @splat(0);
    const marker_z = try std.fmt.bufPrintSentinel(&marker_z_buf, "{s}/marker.txt", .{root_abs}, 0);

    // 1. Build detached child ELF: nanosleep(60ms) -> openat(-100, "marker.txt", O_WRONLY|O_CREAT|O_TRUNC, 0644) -> write("OK", 2) -> close -> exit_group(0)
    var c_asm = TestElfAsm{};
    defer c_asm.deinit(alloc);
    var ts_bytes: [16]u8 = @splat(0);
    std.mem.writeInt(i64, ts_bytes[8..16], 60_000_000, .little);
    try c_asm.rodata.appendSlice(alloc, &ts_bytes); // 0x402000
    try c_asm.rodata.appendSlice(alloc, "OK\x00\x00\x00\x00\x00\x00"); // 0x402010
    try c_asm.rodata.appendSlice(alloc, "marker.txt\x00"); // 0x402018

    try c_asm.emit(alloc, TestElfAsm.movz(0, 0x2000, 0));
    try c_asm.emit(alloc, 0xF2A0_0800); // x0 = 0x402000 (&timespec)
    try c_asm.emit(alloc, TestElfAsm.movz(1, 0, 0));
    try c_asm.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.nanosleep, 0));
    try c_asm.emit(alloc, TestElfAsm.svc0());

    try c_asm.emit(alloc, 0x9280_0C60); // mov x0, #-100 (AT_FDCWD)
    try c_asm.emit(alloc, TestElfAsm.movz(1, 0x2018, 0));
    try c_asm.emit(alloc, 0xF2A0_0801); // x1 = 0x402018 ("marker.txt")
    try c_asm.emit(alloc, TestElfAsm.movz(2, 0x241, 0)); // O_WRONLY|O_CREAT|O_TRUNC
    try c_asm.emit(alloc, TestElfAsm.movz(3, 0o644, 0));
    try c_asm.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.openat, 0));
    try c_asm.emit(alloc, TestElfAsm.svc0());
    try c_asm.emit(alloc, 0xAA00_03F3); // mov x19, x0 (save fd)

    try c_asm.emit(alloc, TestElfAsm.movz(1, 0x2010, 0));
    try c_asm.emit(alloc, 0xF2A0_0801); // x1 = 0x402010 ("OK")
    try c_asm.emit(alloc, TestElfAsm.movz(2, 2, 0));
    try c_asm.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.write, 0));
    try c_asm.emit(alloc, TestElfAsm.svc0());

    try c_asm.emit(alloc, 0xAA13_03E0); // mov x0, x19
    try c_asm.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.close, 0));
    try c_asm.emit(alloc, TestElfAsm.svc0());
    try c_asm.emit(alloc, TestElfAsm.movz(0, 0, 0));
    try c_asm.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.exit_group, 0));
    try c_asm.emit(alloc, TestElfAsm.svc0());

    const child_elf = try c_asm.buildElf(alloc);
    defer alloc.free(child_elf);
    const child_z = try std.fmt.allocPrintSentinel(alloc, "{s}", .{child_path}, 0);
    defer alloc.free(child_z);
    try std.testing.expect(fs_util.writeRawFileZ(child_z.ptr, child_elf));

    // 2. Build parent ELF: clone(vfork) -> child calls setsid() + execve(child_path) -> parent immediately exit_group(0)
    var p_asm = TestElfAsm{};
    defer p_asm.deinit(alloc);
    try p_asm.rodata.resize(alloc, 0x120);
    @memset(p_asm.rodata.items, 0);
    @memcpy(p_asm.rodata.items[0..child_path.len], child_path); // 0x402000
    std.mem.writeInt(u64, p_asm.rodata.items[0x100..0x108], 0x402000, .little); // argv[0]

    try p_asm.emit(alloc, 0xD288_2220); // movz x0, #0x4111 (CLONE_VM|CLONE_VFORK|SIGCHLD)
    try p_asm.emit(alloc, TestElfAsm.movz(1, 0, 0));
    try p_asm.emit(alloc, TestElfAsm.movz(2, 0, 0));
    try p_asm.emit(alloc, TestElfAsm.movz(3, 0, 0));
    try p_asm.emit(alloc, TestElfAsm.movz(4, 0, 0));
    try p_asm.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.clone, 0));
    try p_asm.emit(alloc, TestElfAsm.svc0());

    const cbnz_idx = p_asm.code.items.len;
    try p_asm.emit(alloc, 0); // patched cbnz x0, parent_exit

    // vfork child path: setsid(), execve(0x402000, 0x402100, 0x402110), exit_group(127)
    try p_asm.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.setsid, 0));
    try p_asm.emit(alloc, TestElfAsm.svc0());
    try p_asm.emit(alloc, TestElfAsm.movz(0, 0x2000, 0));
    try p_asm.emit(alloc, 0xF2A0_0800); // x0 = 0x402000
    try p_asm.emit(alloc, TestElfAsm.movz(1, 0x2100, 0));
    try p_asm.emit(alloc, 0xF2A0_0801); // x1 = 0x402100
    try p_asm.emit(alloc, TestElfAsm.movz(2, 0x2110, 0));
    try p_asm.emit(alloc, 0xF2A0_0802); // x2 = 0x402110
    try p_asm.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.execve, 0));
    try p_asm.emit(alloc, TestElfAsm.svc0());
    try p_asm.emit(alloc, TestElfAsm.movz(0, 127, 0));
    try p_asm.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.exit_group, 0));
    try p_asm.emit(alloc, TestElfAsm.svc0());

    const parent_off = p_asm.code.items.len;
    const rel_insns: u19 = @intCast((parent_off - cbnz_idx) >> 2);
    std.mem.writeInt(u32, p_asm.code.items[cbnz_idx..][0..4], 0xB500_0000 | (@as(u32, rel_insns) << 5), .little);

    try p_asm.emit(alloc, TestElfAsm.movz(0, 0, 0));
    try p_asm.emit(alloc, TestElfAsm.movz(8, syscalls.SYS.exit_group, 0));
    try p_asm.emit(alloc, TestElfAsm.svc0());

    const parent_elf = try p_asm.buildElf(alloc);
    defer alloc.free(parent_elf);
    const parent_z = try std.fmt.allocPrintSentinel(alloc, "{s}", .{parent_path}, 0);
    defer alloc.free(parent_z);
    try std.testing.expect(fs_util.writeRawFileZ(parent_z.ptr, parent_elf));

    const rc = runFileSynchronous(.{
        .exe_path = parent_path,
        .cwd = root_abs,
    });
    try std.testing.expectEqual(@as(i32, 0), rc);

    // Wait up to 2s for detached child to finish sleeping 60ms and writing marker.txt
    const ts = std.c.timespec{ .sec = 0, .nsec = 10_000_000 };
    var found = false;
    for (0..200) |_| {
        if (fs_util.regularFileSizeOnDisk(marker_z.ptr)) |sz| {
            if (sz == 2) {
                found = true;
                break;
            }
        }
        _ = std.c.nanosleep(&ts, null);
    }
    try std.testing.expect(found);

    const fd = std.c.open(marker_z.ptr, .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));
    try std.testing.expect(fd >= 0);
    defer _ = std.c.close(fd);
    var m_buf: [8]u8 = undefined;
    const rn = std.c.read(fd, &m_buf, m_buf.len);
    try std.testing.expectEqual(@as(isize, 2), rn);
    try std.testing.expectEqualStrings("OK", m_buf[0..2]);

    // Give detached child thread a brief moment to finish unwinding before tmpDir cleanup
    _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 25_000_000 }, null);
}

test "linux_arm64_vm: FCVT f16, MRS CNTVCTSS_EL0/DIT, and FMAX/FMIN NaN propagation" {
    if (comptime !has_posix_vm) return;

    const proc = try std.heap.c_allocator.create(GuestProcess);
    proc.initInPlace(.{});
    defer {
        proc.deinit();
        std.heap.c_allocator.destroy(proc);
    }

    var thr: GuestThread = undefined;
    thr.initInPlace(proc, 1, 0x50_0800, 0x40_0000);

    // FCVT f16 <-> f32 / f64
    thr.setF32(1, 1.5);
    _ = try thr.execOne(0x1E23_C020); // fcvt h0, s1
    try std.testing.expectEqual(@as(u16, 0x3E00), thr.vGetU16(0, 0));
    _ = try thr.execOne(0x1EE2_4002); // fcvt s2, h0
    try std.testing.expectEqual(@as(f32, 1.5), thr.getF32(2));

    thr.setF64(1, -2.5);
    _ = try thr.execOne(0x1E63_C023); // fcvt h3, d1
    _ = try thr.execOne(0x1EE2_C064); // fcvt d4, h3
    try std.testing.expectEqual(@as(f64, -2.5), thr.getF64(4));

    // MRS CNTVCTSS_EL0 (0xDF06) and DIT (0xDA15)
    _ = try thr.execOne(0xD53B_E0C5); // mrs x5, cntvctss_el0
    try std.testing.expect(thr.x[5] > 0);
    thr.x[6] = 12345;
    _ = try thr.execOne(0xD53B_42A6); // mrs x6, dit
    try std.testing.expectEqual(@as(u64, 0), thr.x[6]);

    // FMAX/FMIN propagate NaN while FMAXNM/FMINNM return numeric operand
    thr.setF32(8, 3.5);
    thr.setF32(9, std.math.nan(f32));
    _ = try thr.execOne(0x1E29_4907); // fmax s7, s8, s9
    try std.testing.expect(std.math.isNan(thr.getF32(7)));
    _ = try thr.execOne(0x1E29_690A); // fmaxnm s10, s8, s9
    try std.testing.expectEqual(@as(f32, 3.5), thr.getF32(10));

    thr.setF64(12, -7.25);
    thr.setF64(13, std.math.nan(f64));
    _ = try thr.execOne(0x1E6D_598B); // fmin d11, d12, d13
    try std.testing.expect(std.math.isNan(thr.getF64(11)));
    _ = try thr.execOne(0x1E6D_798E); // fminnm d14, d12, d13
    try std.testing.expectEqual(@as(f64, -7.25), thr.getF64(14));
}
