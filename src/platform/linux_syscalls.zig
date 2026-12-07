//! Linux `aarch64` Syscall Translation, VFS, Multi-Threading (`clone`/`futex`),
//! `epoll`/`socket`, and Userspace Shell/Subprocess Bridge (`src/platform/linux_syscalls.zig`).
//!
//! Translates Linux AArch64 (`SYS_*`, ABI `struct stat` 128B, `struct epoll_event` 16B,
//! `O_*`, `errno`, `sockaddr`) syscalls onto Darwin/iOS and POSIX host primitives, while
//! intercepting `clone` (vfork/fork) + `execve` + `wait4` into either a nested guest ELF64 VM
//! or the Lightning userspace POSIX shell (`ShellExecHookFn`).

const std = @import("std");
const builtin = @import("builtin");
const fs_util = @import("fs_util.zig");
const bundle = @import("bundle.zig");
const profiler = @import("profiler.zig");
const vm_mod = @import("linux_arm64_vm.zig");

pub const has_posix_vm = (builtin.os.tag != .windows and !builtin.cpu.arch.isWasm());
const HostMutex = if (has_posix_vm) std.c.pthread_mutex_t else u8;
const HostCond = if (has_posix_vm) std.c.pthread_cond_t else u8;
const zero_host_mutex: HostMutex = if (has_posix_vm) .{} else 0;
const zero_host_cond: HostCond = if (has_posix_vm) .{} else 0;
const is_darwin = (builtin.os.tag == .ios or builtin.os.tag == .macos);
const is_ios = (builtin.os.tag == .ios);
const is_linux = (builtin.os.tag == .linux);

pub const ShellExecHookFn = *const fn (
    cwd: []const u8,
    prog: []const u8,
    argv: []const []const u8,
    envp: []const []const u8,
    stdin_fd: c_int,
    stdout_fd: c_int,
    stderr_fd: c_int,
    cancel_flag: *const std.atomic.Value(u8),
) i32;

pub const CanExecHookFn = *const fn (prog: []const u8) bool;

pub const VmProfileStats = struct {
    total_insns: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    blocks_executed: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    block_decodes: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    block_chain_hits: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    generic_fallbacks: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    tlb_slow_walks: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    sym_hook_calls: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    syscalls: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    pub fn reset(self: *VmProfileStats) void {
        self.total_insns.store(0, .monotonic);
        self.blocks_executed.store(0, .monotonic);
        self.block_decodes.store(0, .monotonic);
        self.block_chain_hits.store(0, .monotonic);
        self.generic_fallbacks.store(0, .monotonic);
        self.tlb_slow_walks.store(0, .monotonic);
        self.sym_hook_calls.store(0, .monotonic);
        self.syscalls.store(0, .monotonic);
    }

    pub const Snapshot = struct {
        total_insns: u64,
        blocks_executed: u64,
        block_decodes: u64,
        block_chain_hits: u64,
        generic_fallbacks: u64,
        tlb_slow_walks: u64,
        sym_hook_calls: u64,
        syscalls: u64,
    };

    pub fn snapshot(self: *const VmProfileStats) Snapshot {
        return .{
            .total_insns = self.total_insns.load(.acquire),
            .blocks_executed = self.blocks_executed.load(.acquire),
            .block_decodes = self.block_decodes.load(.acquire),
            .block_chain_hits = self.block_chain_hits.load(.acquire),
            .generic_fallbacks = self.generic_fallbacks.load(.acquire),
            .tlb_slow_walks = self.tlb_slow_walks.load(.acquire),
            .sym_hook_calls = self.sym_hook_calls.load(.acquire),
            .syscalls = self.syscalls.load(.acquire),
        };
    }
};

pub const LinuxProcessConfig = struct {
    exe_path: []const u8 = "",
    cwd: []const u8 = ".",
    argv: []const []const u8 = &.{},
    envp: []const []const u8 = &.{},
    stdin_fd: c_int = 0,
    stdout_fd: c_int = 1,
    stderr_fd: c_int = 2,
    own_stdio_fds: bool = false,
    is_tty: bool = false,
    tty_rows: u16 = 24,
    tty_cols: u16 = 80,
    pid_override: u32 = 0,
    ppid: u32 = 1,
    shell_exec_fn: ?ShellExecHookFn = null,
    can_exec_fn: ?CanExecHookFn = null,
    cancel_flag: ?*std.atomic.Value(u8) = null,
    max_steps_per_thread: u64 = 0,
    profile_out: ?*VmProfileStats = null,
};

// ============================================================================
// SpinLock & Host C Bindings
// ============================================================================

pub const SpinLock = struct {
    locked: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

    pub fn lock(self: *SpinLock) void {
        while (self.locked.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlock(self: *SpinLock) void {
        self.locked.store(0, .release);
    }
};

const HostPollFd = extern struct {
    fd: c_int,
    events: i16,
    revents: i16 = 0,
};

const HostIovec = extern struct {
    iov_base: ?*anyopaque,
    iov_len: usize,
};

const HostMsgHdr = if (is_darwin) extern struct {
    msg_name: ?*anyopaque = null,
    msg_namelen: u32 = 0,
    msg_iov: ?[*]HostIovec = null,
    msg_iovlen: c_int = 0,
    msg_control: ?*anyopaque = null,
    msg_controllen: u32 = 0,
    msg_flags: c_int = 0,
} else extern struct {
    msg_name: ?*anyopaque = null,
    msg_namelen: u32 = 0,
    msg_iov: ?[*]HostIovec = null,
    msg_iovlen: usize = 0,
    msg_control: ?*anyopaque = null,
    msg_controllen: usize = 0,
    msg_flags: c_int = 0,
};

const HostFlock = if (is_darwin) extern struct {
    l_start: i64 = 0,
    l_len: i64 = 0,
    l_pid: i32 = 0,
    l_type: i16 = 0,
    l_whence: i16 = 0,
} else extern struct {
    l_type: i16 = 0,
    l_whence: i16 = 0,
    l_start: i64 = 0,
    l_len: i64 = 0,
    l_pid: i32 = 0,
};

const HostStatFsDarwin = extern struct {
    bsize: u32 = 4096,
    iosize: i32 = 4096,
    blocks: u64 = 1048576,
    bfree: u64 = 524288,
    bavail: u64 = 524288,
    files: u64 = 100000,
    ffree: u64 = 90000,
    fsid: [2]i32 = .{ 0, 0 },
    owner: u32 = 0,
    type_num: u32 = 0,
    flags: u32 = 0,
    fssubtype: u32 = 0,
    fstypename: [16]u8 = @splat(0),
    mntonname: [1024]u8 = @splat(0),
    mntfromname: [1024]u8 = @splat(0),
    flags_ext: u32 = 0,
    reserved: [7]u32 = @splat(0),
};

const host_c = if (has_posix_vm) struct {
    extern "c" fn open(path: [*:0]const u8, oflag: c_int, ...) c_int;
    extern "c" fn openat(dirfd: c_int, path: [*:0]const u8, oflag: c_int, ...) c_int;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
    extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
    extern "c" fn pread(fd: c_int, buf: [*]u8, count: usize, offset: i64) isize;
    extern "c" fn pwrite(fd: c_int, buf: [*]const u8, count: usize, offset: i64) isize;
    extern "c" fn lseek(fd: c_int, offset: i64, whence: c_int) i64;
    extern "c" fn dup(fd: c_int) c_int;
    extern "c" fn pipe(fds: *[2]c_int) c_int;
    extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
    extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
    extern "c" fn posix_openpt(oflag: c_int) c_int;
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname_r(fd: c_int, buf: [*]u8, buflen: usize) c_int;
    extern "c" fn flock(fd: c_int, operation: c_int) c_int;
    extern "c" fn poll(fds: [*]HostPollFd, nfds: c_ulong, timeout: c_int) c_int;
    extern "c" fn fsync(fd: c_int) c_int;
    extern "c" fn fdatasync(fd: c_int) c_int;
    extern "c" fn ftruncate(fd: c_int, length: i64) c_int;
    extern "c" fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
    extern "c" fn unlink(path: [*:0]const u8) c_int;
    extern "c" fn rmdir(path: [*:0]const u8) c_int;
    extern "c" fn rename(old: [*:0]const u8, new: [*:0]const u8) c_int;
    extern "c" fn chmod(path: [*:0]const u8, mode: c_uint) c_int;
    extern "c" fn fchmod(fd: c_int, mode: c_uint) c_int;
    extern "c" fn link(old: [*:0]const u8, new: [*:0]const u8) c_int;
    extern "c" fn symlink(target: [*:0]const u8, linkpath: [*:0]const u8) c_int;
    extern "c" fn readlink(path: [*:0]const u8, buf: [*]u8, bufsiz: usize) isize;
    extern "c" fn chdir(path: [*:0]const u8) c_int;
    extern "c" fn fchdir(fd: c_int) c_int;
    extern "c" fn utimensat(dirfd: c_int, path: ?[*:0]const u8, times: ?[*]const [2]i64, flags: c_int) c_int;
    extern "c" fn futimens(fd: c_int, times: ?[*]const [2]i64) c_int;
    extern "c" fn getpid() c_int;
    extern "c" fn nanosleep(req: *const std.c.timespec, rem: ?*std.c.timespec) c_int;
    extern "c" fn clock_gettime(clk_id: c_int, tp: *std.c.timespec) c_int;
    extern "c" fn isatty(fd: c_int) c_int;
    extern "c" fn socket(domain: c_int, sock_type: c_int, proto: c_int) c_int;
    extern "c" fn socketpair(domain: c_int, sock_type: c_int, proto: c_int, sv: *[2]c_int) c_int;
    extern "c" fn bind(fd: c_int, addr: *const anyopaque, len: u32) c_int;
    extern "c" fn listen(fd: c_int, backlog: c_int) c_int;
    extern "c" fn accept(fd: c_int, addr: ?*anyopaque, len: ?*u32) c_int;
    extern "c" fn connect(fd: c_int, addr: *const anyopaque, len: u32) c_int;
    extern "c" fn getsockname(fd: c_int, addr: *anyopaque, len: *u32) c_int;
    extern "c" fn getpeername(fd: c_int, addr: *anyopaque, len: *u32) c_int;
    extern "c" fn sendto(fd: c_int, buf: [*]const u8, len: usize, flags: c_int, addr: ?*const anyopaque, alen: u32) isize;
    extern "c" fn recvfrom(fd: c_int, buf: [*]u8, len: usize, flags: c_int, addr: ?*anyopaque, alen: ?*u32) isize;
    extern "c" fn sendmsg(fd: c_int, msg: *const HostMsgHdr, flags: c_int) isize;
    extern "c" fn recvmsg(fd: c_int, msg: *HostMsgHdr, flags: c_int) isize;
    extern "c" fn setsockopt(fd: c_int, level: c_int, optname: c_int, optval: *const anyopaque, optlen: u32) c_int;
    extern "c" fn getsockopt(fd: c_int, level: c_int, optname: c_int, optval: *anyopaque, optlen: *u32) c_int;
    extern "c" fn shutdown(fd: c_int, how: c_int) c_int;
    extern "c" fn arc4random_buf(buf: [*]u8, nbytes: usize) void;
    extern "c" fn pthread_mutex_init(m: *std.c.pthread_mutex_t, attr: ?*const anyopaque) c_int;
    extern "c" fn pthread_mutex_destroy(m: *std.c.pthread_mutex_t) c_int;
    extern "c" fn pthread_mutex_lock(m: *std.c.pthread_mutex_t) c_int;
    extern "c" fn pthread_mutex_unlock(m: *std.c.pthread_mutex_t) c_int;
    extern "c" fn pthread_cond_init(c: *std.c.pthread_cond_t, attr: ?*const anyopaque) c_int;
    extern "c" fn pthread_cond_destroy(c: *std.c.pthread_cond_t) c_int;
    extern "c" fn pthread_cond_timedwait(c: *std.c.pthread_cond_t, m: *std.c.pthread_mutex_t, abstime: *const std.c.timespec) c_int;
    extern "c" fn pthread_cond_signal(c: *std.c.pthread_cond_t) c_int;
    extern "c" fn pthread_cond_broadcast(c: *std.c.pthread_cond_t) c_int;
} else struct {};

// ============================================================================
// Linux AArch64 Syscall Numbers & Exact ABI Definitions
// ============================================================================

pub const SYS = struct {
    pub const getcwd = 17;
    pub const eventfd2 = 19;
    pub const epoll_create1 = 20;
    pub const epoll_ctl = 21;
    pub const epoll_pwait = 22;
    pub const dup = 23;
    pub const dup3 = 24;
    pub const fcntl = 25;
    pub const ioctl = 29;
    pub const ioprio_set = 30;
    pub const flock = 32;
    pub const mknodat = 33;
    pub const mkdirat = 34;
    pub const unlinkat = 35;
    pub const symlinkat = 36;
    pub const linkat = 37;
    pub const renameat = 38;
    pub const statfs = 43;
    pub const fstatfs = 44;
    pub const truncate = 45;
    pub const ftruncate = 46;
    pub const fallocate = 47;
    pub const faccessat = 48;
    pub const chdir = 49;
    pub const fchdir = 50;
    pub const chroot = 51;
    pub const fchmod = 52;
    pub const fchmodat = 53;
    pub const fchownat = 54;
    pub const fchown = 55;
    pub const openat = 56;
    pub const close = 57;
    pub const pipe2 = 59;
    pub const getdents64 = 61;
    pub const lseek = 62;
    pub const read = 63;
    pub const write = 64;
    pub const readv = 65;
    pub const writev = 66;
    pub const pread64 = 67;
    pub const pwrite64 = 68;
    pub const preadv = 69;
    pub const pwritev = 70;
    pub const sendfile = 71;
    pub const pselect6 = 72;
    pub const ppoll = 73;
    pub const splice = 76;
    pub const readlinkat = 78;
    pub const newfstatat = 79;
    pub const fstat = 80;
    pub const sync = 81;
    pub const fsync = 82;
    pub const fdatasync = 83;
    pub const utimensat = 88;
    pub const capget = 90;
    pub const capset = 91;
    pub const exit = 93;
    pub const exit_group = 94;
    pub const waitid = 95;
    pub const set_tid_address = 96;
    pub const unshare = 97;
    pub const futex = 98;
    pub const set_robust_list = 99;
    pub const get_robust_list = 100;
    pub const nanosleep = 101;
    pub const getitimer = 102;
    pub const setitimer = 103;
    pub const timer_create = 107;
    pub const timer_settime = 110;
    pub const timer_delete = 111;
    pub const clock_gettime = 113;
    pub const clock_getres = 114;
    pub const clock_nanosleep = 115;
    pub const ptrace = 117;
    pub const sched_setparam = 118;
    pub const sched_setscheduler = 119;
    pub const sched_getscheduler = 120;
    pub const sched_getparam = 121;
    pub const sched_setaffinity = 122;
    pub const sched_getaffinity = 123;
    pub const sched_yield = 124;
    pub const sched_get_priority_max = 125;
    pub const sched_get_priority_min = 126;
    pub const kill = 129;
    pub const tkill = 130;
    pub const tgkill = 131;
    pub const sigaltstack = 132;
    pub const rt_sigsuspend = 133;
    pub const rt_sigaction = 134;
    pub const rt_sigprocmask = 135;
    pub const rt_sigpending = 136;
    pub const rt_sigtimedwait = 137;
    pub const rt_sigreturn = 139;
    pub const setpriority = 140;
    pub const getpriority = 141;
    pub const setregid = 143;
    pub const setgid = 144;
    pub const setreuid = 145;
    pub const setuid = 146;
    pub const setresuid = 147;
    pub const getresuid = 148;
    pub const setresgid = 149;
    pub const getresgid = 150;
    pub const setpgid = 154;
    pub const getpgid = 155;
    pub const getsid = 156;
    pub const setsid = 157;
    pub const getgroups = 158;
    pub const setgroups = 159;
    pub const uname = 160;
    pub const getrlimit = 163;
    pub const getrusage = 165;
    pub const umask = 166;
    pub const prctl = 167;
    pub const getcpu = 168;
    pub const gettimeofday = 169;
    pub const getpid = 172;
    pub const getppid = 173;
    pub const getuid = 174;
    pub const geteuid = 175;
    pub const getgid = 176;
    pub const getegid = 177;
    pub const gettid = 178;
    pub const sysinfo = 179;
    pub const socket = 198;
    pub const socketpair = 199;
    pub const bind = 200;
    pub const listen = 201;
    pub const accept = 202;
    pub const connect = 203;
    pub const getsockname = 204;
    pub const getpeername = 205;
    pub const sendto = 206;
    pub const recvfrom = 207;
    pub const setsockopt = 208;
    pub const getsockopt = 209;
    pub const shutdown = 210;
    pub const sendmsg = 211;
    pub const recvmsg = 212;
    pub const brk = 214;
    pub const munmap = 215;
    pub const mremap = 216;
    pub const clone = 220;
    pub const execve = 221;
    pub const mmap = 222;
    pub const fadvise64 = 223;
    pub const mprotect = 226;
    pub const msync = 227;
    pub const mlock = 228;
    pub const munlock = 229;
    pub const mlockall = 230;
    pub const munlockall = 231;
    pub const mincore = 232;
    pub const madvise = 233;
    pub const accept4 = 242;
    pub const recvmmsg = 243;
    pub const wait4 = 260;
    pub const prlimit64 = 261;
    pub const sendmmsg = 269;
    pub const process_vm_readv = 270;
    pub const renameat2 = 276;
    pub const getrandom = 278;
    pub const memfd_create = 279;
    pub const membarrier = 283;
    pub const copy_file_range = 285;
    pub const preadv2 = 286;
    pub const pwritev2 = 287;
    pub const statx = 291;
    pub const rseq = 293;
    pub const clone3 = 435;
    pub const close_range = 436;
    pub const openat2 = 437;
    pub const faccessat2 = 439;
    pub const epoll_pwait2 = 441;
    pub const landlock_create_ruleset = 444;
    pub const landlock_add_rule = 445;
    pub const landlock_restrict_self = 446;
    pub const fchmodat2 = 452;
};

pub const LinuxErr = struct {
    pub const EPERM: i64 = 1;
    pub const ENOENT: i64 = 2;
    pub const ESRCH: i64 = 3;
    pub const EINTR: i64 = 4;
    pub const EIO: i64 = 5;
    pub const ENXIO: i64 = 6;
    pub const EBADF: i64 = 9;
    pub const ECHILD: i64 = 10;
    pub const EAGAIN: i64 = 11;
    pub const ENOMEM: i64 = 12;
    pub const EACCES: i64 = 13;
    pub const EFAULT: i64 = 14;
    pub const EBUSY: i64 = 16;
    pub const EEXIST: i64 = 17;
    pub const EXDEV: i64 = 18;
    pub const ENODEV: i64 = 19;
    pub const ENOTDIR: i64 = 20;
    pub const EISDIR: i64 = 21;
    pub const EINVAL: i64 = 22;
    pub const EMFILE: i64 = 24;
    pub const ENOTTY: i64 = 25;
    pub const ENOSPC: i64 = 28;
    pub const ESPIPE: i64 = 29;
    pub const EROFS: i64 = 30;
    pub const EPIPE: i64 = 32;
    pub const ERANGE: i64 = 34;
    pub const ENAMETOOLONG: i64 = 36;
    pub const ENOSYS: i64 = 38;
    pub const ENOTEMPTY: i64 = 39;
    pub const ELOOP: i64 = 40;
    pub const ENOTSOCK: i64 = 88;
    pub const EDESTADDRREQ: i64 = 89;
    pub const EMSGSIZE: i64 = 90;
    pub const EOPNOTSUPP: i64 = 95;
    pub const EAFNOSUPPORT: i64 = 97;
    pub const EADDRINUSE: i64 = 98;
    pub const EADDRNOTAVAIL: i64 = 99;
    pub const ENETDOWN: i64 = 100;
    pub const ENETUNREACH: i64 = 101;
    pub const ECONNRESET: i64 = 104;
    pub const ENOBUFS: i64 = 105;
    pub const EISCONN: i64 = 106;
    pub const ENOTCONN: i64 = 107;
    pub const ETIMEDOUT: i64 = 110;
    pub const ECONNREFUSED: i64 = 111;
    pub const EALREADY: i64 = 114;
    pub const EINPROGRESS: i64 = 115;
};

pub const LinuxStatArm64 = extern struct {
    st_dev: u64 = 0,
    st_ino: u64 = 0,
    st_mode: u32 = 0,
    st_nlink: u32 = 0,
    st_uid: u32 = 0,
    st_gid: u32 = 0,
    st_rdev: u64 = 0,
    __pad1: u64 = 0,
    st_size: i64 = 0,
    st_blksize: i32 = 4096,
    __pad2: i32 = 0,
    st_blocks: i64 = 0,
    st_atime_sec: i64 = 0,
    st_atime_nsec: i64 = 0,
    st_mtime_sec: i64 = 0,
    st_mtime_nsec: i64 = 0,
    st_ctime_sec: i64 = 0,
    st_ctime_nsec: i64 = 0,
    __unused: [2]i32 = .{ 0, 0 },

    comptime {
        std.debug.assert(@sizeOf(LinuxStatArm64) == 128);
    }
};

pub const LinuxStatx = extern struct {
    stx_mask: u32 = 0,
    stx_blksize: u32 = 4096,
    stx_attributes: u64 = 0,
    stx_nlink: u32 = 1,
    stx_uid: u32 = 1000,
    stx_gid: u32 = 1000,
    stx_mode: u16 = 0,
    __spare0: u16 = 0,
    stx_ino: u64 = 1,
    stx_size: u64 = 0,
    stx_blocks: u64 = 0,
    stx_attributes_mask: u64 = 0,
    stx_atime_sec: i64 = 0,
    stx_atime_nsec: u32 = 0,
    __pad1: i32 = 0,
    stx_btime_sec: i64 = 0,
    stx_btime_nsec: u32 = 0,
    __pad2: i32 = 0,
    stx_ctime_sec: i64 = 0,
    stx_ctime_nsec: u32 = 0,
    __pad3: i32 = 0,
    stx_mtime_sec: i64 = 0,
    stx_mtime_nsec: u32 = 0,
    __pad4: i32 = 0,
    stx_rdev_major: u32 = 0,
    stx_rdev_minor: u32 = 0,
    stx_dev_major: u32 = 0,
    stx_dev_minor: u32 = 0,
    stx_mnt_id: u64 = 0,
    stx_dio_mem_align: u32 = 0,
    stx_dio_offset_align: u32 = 0,
    __spare3: [12]u64 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(LinuxStatx) == 256);
    }
};

pub const LinuxEpollEventArm64 = extern struct {
    events: u32 = 0,
    _pad: u32 = 0,
    data: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(LinuxEpollEventArm64) == 16);
    }
};

pub const LinuxTimespec = extern struct {
    tv_sec: i64 = 0,
    tv_nsec: i64 = 0,
};

pub const LinuxKernelTermios = extern struct {
    c_iflag: u32 = 0x0500, // ICRNL | IXON
    c_oflag: u32 = 0x0005, // OPOST | ONLCR
    c_cflag: u32 = 0x00BF, // B38400 | CS8 | CREAD
    c_lflag: u32 = 0x8A3B, // ISIG | ICANON | ECHO | ECHOE | ECHOK | IEXTEN
    c_line: u8 = 0,
    c_cc: [19]u8 = .{ 3, 28, 127, 21, 4, 0, 1, 0, 17, 19, 26, 0, 18, 15, 23, 22, 0, 0, 0 },
};

pub const LinuxWinsize = extern struct {
    ws_row: u16 = 24,
    ws_col: u16 = 80,
    ws_xpixel: u16 = 0,
    ws_ypixel: u16 = 0,
};

pub const LinuxSysinfo = extern struct {
    uptime: i64 = 1234,
    loads: [3]u64 = .{ 65536, 65536, 65536 },
    totalram: u64 = 4 * 1024 * 1024 * 1024,
    freeram: u64 = 2 * 1024 * 1024 * 1024,
    sharedram: u64 = 64 * 1024 * 1024,
    bufferram: u64 = 64 * 1024 * 1024,
    totalswap: u64 = 0,
    freeswap: u64 = 0,
    procs: u16 = 8,
    pad: u16 = 0,
    pad2: u32 = 0,
    totalhigh: u64 = 0,
    freehigh: u64 = 0,
    mem_unit: u32 = 1,
    _f: [8]u8 = @splat(0),
};

pub fn darwinErrnoToLinux(host_err: c_int) i64 {
    if (is_linux) return -@as(i64, host_err);
    return -switch (host_err) {
        1 => LinuxErr.EPERM,
        2 => LinuxErr.ENOENT,
        3 => LinuxErr.ESRCH,
        4 => LinuxErr.EINTR,
        5 => LinuxErr.EIO,
        6 => LinuxErr.ENXIO,
        9 => LinuxErr.EBADF,
        10 => LinuxErr.ECHILD,
        12 => LinuxErr.ENOMEM,
        13 => LinuxErr.EACCES,
        14 => LinuxErr.EFAULT,
        16 => LinuxErr.EBUSY,
        17 => LinuxErr.EEXIST,
        18 => LinuxErr.EXDEV,
        19 => LinuxErr.ENODEV,
        20 => LinuxErr.ENOTDIR,
        21 => LinuxErr.EISDIR,
        22 => LinuxErr.EINVAL,
        24 => LinuxErr.EMFILE,
        25 => LinuxErr.ENOTTY,
        28 => LinuxErr.ENOSPC,
        29 => LinuxErr.ESPIPE,
        30 => LinuxErr.EROFS,
        32 => LinuxErr.EPIPE,
        34 => LinuxErr.ERANGE,
        35 => LinuxErr.EAGAIN,
        36 => LinuxErr.EINPROGRESS,
        37 => LinuxErr.EALREADY,
        38 => LinuxErr.ENOTSOCK,
        39 => LinuxErr.EDESTADDRREQ,
        40 => LinuxErr.EMSGSIZE,
        43 => 93, // EPROTONOSUPPORT
        44 => 94, // ESOCKTNOSUPPORT
        45, 102 => LinuxErr.EOPNOTSUPP,
        46 => 96, // EPFNOSUPPORT
        47 => LinuxErr.EAFNOSUPPORT,
        48 => LinuxErr.EADDRINUSE,
        49 => LinuxErr.EADDRNOTAVAIL,
        50 => LinuxErr.ENETDOWN,
        51 => LinuxErr.ENETUNREACH,
        54 => LinuxErr.ECONNRESET,
        55 => LinuxErr.ENOBUFS,
        56 => LinuxErr.EISCONN,
        57 => LinuxErr.ENOTCONN,
        60 => LinuxErr.ETIMEDOUT,
        61 => LinuxErr.ECONNREFUSED,
        62 => LinuxErr.ELOOP,
        63 => LinuxErr.ENAMETOOLONG,
        66 => LinuxErr.ENOTEMPTY,
        78 => LinuxErr.ENOSYS,
        else => LinuxErr.EINVAL,
    };
}

fn currentNegErrno() i64 {
    return darwinErrnoToLinux(std.c._errno().*);
}

fn linuxOpenFlagsToHost(lflags: u32) c_int {
    if (is_linux) return @bitCast(lflags);
    // Linux O_PATH (0o10000000) requests a path-only fd without opening/truncating contents;
    // when combined with O_NOFOLLOW on a symlink it opens the symlink itself (Darwin O_SYMLINK).
    if ((lflags & 0o10000000) != 0) {
        var hf: c_int = 0; // O_RDONLY
        if ((lflags & 0o4000) != 0) hf |= 0x0004; // O_NONBLOCK
        if ((lflags & 0o40000) != 0) hf |= 0x0010_0000; // O_DIRECTORY
        if ((lflags & 0o100000) != 0) hf |= 0x0020_0000; // Darwin O_SYMLINK (matches Linux O_PATH|O_NOFOLLOW)
        if ((lflags & 0o2000000) != 0) hf |= 0x0100_0000; // O_CLOEXEC
        return hf;
    }
    var hf: c_int = @intCast(lflags & 0o3); // O_RDONLY/O_WRONLY/O_RDWR match (0,1,2)
    if ((lflags & 0o100) != 0) hf |= 0x0200; // O_CREAT
    if ((lflags & 0o200) != 0) hf |= 0x0800; // O_EXCL
    if ((lflags & 0o1000) != 0) hf |= 0x0400; // O_TRUNC
    if ((lflags & 0o2000) != 0) hf |= 0x0008; // O_APPEND
    if ((lflags & 0o4000) != 0) hf |= 0x0004; // O_NONBLOCK
    if ((lflags & 0o40000) != 0) hf |= 0x0010_0000; // O_DIRECTORY (arm64-linux 0o40000 -> Darwin 0x100000)
    if ((lflags & 0o100000) != 0) hf |= 0x0100; // O_NOFOLLOW (arm64-linux 0o100000 -> Darwin 0x100)
    if ((lflags & 0o2000000) != 0) hf |= 0x0100_0000; // O_CLOEXEC
    return hf;
}

// ============================================================================
// Synthetic Child Process Registry (`isSyntheticPidAlive`)
// ============================================================================

const MaxTrackedSyntheticPids = 128;

const SynthPidEntry = struct {
    pid: u32 = 0,
    ppid: u32 = 1,
    pgid: u32 = 1000,
    start_ticks: u64 = 100,
    comm_len: u8 = 0,
    comm: [16]u8 = @splat(0),
};

var g_next_synth_pid: std.atomic.Value(u32) = std.atomic.Value(u32).init(20000);
var g_synth_pids_lock: SpinLock = .{};
var g_synth_pids: [MaxTrackedSyntheticPids]u32 = @splat(0);
var g_synth_pid_meta: [MaxTrackedSyntheticPids]SynthPidEntry = @splat(.{});
var g_unix_chdir_lock: SpinLock = .{};

const MaxPtyDevices: usize = 64;
const PtySlaveEntry = struct {
    active: bool = false,
    is_virtual: bool = false,
    unclaimed_slave_fd: c_int = -1,
    master_ino: u64 = 0,
    slave_ino: u64 = 0,
    master_refs: u32 = 0,
    ws: LinuxWinsize = .{},
    termios: LinuxKernelTermios = .{},
    path_len: u8 = 0,
    path_buf: [64]u8 = @splat(0),
};
var g_pty_lock: SpinLock = .{};
var g_pty_next_idx: u16 = 1;
var g_pty_entries: [MaxPtyDevices]PtySlaveEntry = @splat(.{});
var g_force_virtual_pty: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

pub fn setForceVirtualPtyForTesting(force: bool) void {
    g_force_virtual_pty.store(force, .release);
}

fn hostFdIno(host_fd: c_int) u64 {
    if (comptime !has_posix_vm) return 0;
    if (host_fd < 0) return 0;
    if (comptime is_darwin) {
        var st: std.c.Stat = undefined;
        return if (std.c.fstat(host_fd, &st) == 0) hostUnsignedBitsToU64(st.ino) else 0;
    } else if (comptime is_linux) {
        var stx: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(host_fd, "", 0x1000, @bitCast(@as(u32, 0x07ff)), &stx);
        return if (@as(isize, @bitCast(rc)) == 0) stx.ino else 0;
    }
    return 0;
}

fn pickPtySlotLocked() struct { idx: usize, stale_fd: c_int } {
    const start: usize = (@as(usize, g_pty_next_idx) -| 1) % MaxPtyDevices;
    var pick: usize = start;
    var found_free = false;
    var off: usize = 0;
    while (off < MaxPtyDevices) : (off += 1) {
        const cand = (start + off) % MaxPtyDevices;
        if (!g_pty_entries[cand].active) {
            pick = cand;
            found_free = true;
            break;
        }
    }
    const next_pos = (pick + 1) % MaxPtyDevices;
    g_pty_next_idx = @intCast(next_pos + 1);
    const stale_fd = g_pty_entries[pick].unclaimed_slave_fd;
    g_pty_entries[pick].unclaimed_slave_fd = -1;
    return .{ .idx = pick, .stale_fd = stale_fd };
}

fn registerPtySlave(path: []const u8, rows: u16, cols: u16) u16 {
    var stale_fd: c_int = -1;
    const pty_num: u16 = blk: {
        g_pty_lock.lock();
        defer g_pty_lock.unlock();
        const picked = pickPtySlotLocked();
        stale_fd = picked.stale_fd;
        var e = &g_pty_entries[picked.idx];
        e.* = .{
            .active = true,
            .is_virtual = false,
            .unclaimed_slave_fd = -1,
            .master_ino = 0,
            .slave_ino = 0,
            .master_refs = 1,
            .ws = .{
                .ws_row = if (rows > 0) rows else 24,
                .ws_col = if (cols > 0) cols else 80,
            },
            .termios = .{},
        };
        const n = @min(path.len, e.path_buf.len - 1);
        if (n > 0) @memcpy(e.path_buf[0..n], path[0..n]);
        e.path_len = @intCast(n);
        break :blk @intCast(picked.idx + 1);
    };
    if (has_posix_vm and stale_fd >= 0) _ = host_c.close(stale_fd);
    return pty_num;
}

fn registerVirtualPty(slave_fd: c_int, master_ino: u64, slave_ino: u64, rows: u16, cols: u16) u16 {
    var stale_fd: c_int = -1;
    const pty_num: u16 = blk: {
        g_pty_lock.lock();
        defer g_pty_lock.unlock();
        const picked = pickPtySlotLocked();
        stale_fd = picked.stale_fd;
        const pnum: u16 = @intCast(picked.idx + 1);
        var e = &g_pty_entries[picked.idx];
        e.* = .{
            .active = true,
            .is_virtual = true,
            .unclaimed_slave_fd = slave_fd,
            .master_ino = master_ino,
            .slave_ino = slave_ino,
            .master_refs = 1,
            .ws = .{
                .ws_row = if (rows > 0) rows else 24,
                .ws_col = if (cols > 0) cols else 80,
            },
            .termios = .{},
        };
        const gp = std.fmt.bufPrint(e.path_buf[0 .. e.path_buf.len - 1], "/dev/pts/{d}", .{pnum}) catch "/dev/pts/1";
        e.path_len = @intCast(gp.len);
        break :blk pnum;
    };
    if (has_posix_vm and stale_fd >= 0) _ = host_c.close(stale_fd);
    return pty_num;
}

fn retainPtyMaster(idx: u16) void {
    if (idx == 0 or idx > MaxPtyDevices) return;
    g_pty_lock.lock();
    defer g_pty_lock.unlock();
    const e = &g_pty_entries[idx - 1];
    if (e.active) e.master_refs +|= 1;
}

fn releasePtyMaster(idx: u16) void {
    if (idx == 0 or idx > MaxPtyDevices) return;
    var unclaimed: c_int = -1;
    {
        g_pty_lock.lock();
        defer g_pty_lock.unlock();
        const e = &g_pty_entries[idx - 1];
        if (e.master_refs > 0) e.master_refs -= 1;
        if (e.master_refs == 0) {
            unclaimed = e.unclaimed_slave_fd;
            e.unclaimed_slave_fd = -1;
            e.active = false;
        }
    }
    if (has_posix_vm and unclaimed >= 0) {
        _ = host_c.close(unclaimed);
    }
}

fn lookupVirtualPtyByIno(ino: u64, retain_if_master: bool) ?struct { pty_index: u16, is_master: bool } {
    if (ino == 0) return null;
    g_pty_lock.lock();
    defer g_pty_lock.unlock();
    for (&g_pty_entries, 0..) |*e, i| {
        if (!e.is_virtual) continue;
        if (e.active and e.master_ino == ino) {
            if (retain_if_master) e.master_refs +|= 1;
            return .{ .pty_index = @intCast(i + 1), .is_master = true };
        }
        if (e.slave_ino == ino) {
            return .{ .pty_index = @intCast(i + 1), .is_master = false };
        }
    }
    return null;
}

fn isPtyActive(idx: u16) bool {
    if (idx == 0 or idx > MaxPtyDevices) return false;
    g_pty_lock.lock();
    defer g_pty_lock.unlock();
    return g_pty_entries[idx - 1].active;
}

fn getPtyWinsize(idx: u16) LinuxWinsize {
    if (idx == 0 or idx > MaxPtyDevices) return .{};
    g_pty_lock.lock();
    defer g_pty_lock.unlock();
    return g_pty_entries[idx - 1].ws;
}

fn setPtyWinsize(idx: u16, ws: LinuxWinsize) void {
    if (idx == 0 or idx > MaxPtyDevices) return;
    g_pty_lock.lock();
    defer g_pty_lock.unlock();
    var e = &g_pty_entries[idx - 1];
    if (ws.ws_row > 0) e.ws.ws_row = ws.ws_row;
    if (ws.ws_col > 0) e.ws.ws_col = ws.ws_col;
    e.ws.ws_xpixel = ws.ws_xpixel;
    e.ws.ws_ypixel = ws.ws_ypixel;
}

fn getPtyTermios(idx: u16) LinuxKernelTermios {
    if (idx == 0 or idx > MaxPtyDevices) return .{};
    g_pty_lock.lock();
    defer g_pty_lock.unlock();
    return g_pty_entries[idx - 1].termios;
}

fn setPtyTermios(idx: u16, t: LinuxKernelTermios) void {
    if (idx == 0 or idx > MaxPtyDevices) return;
    g_pty_lock.lock();
    defer g_pty_lock.unlock();
    g_pty_entries[idx - 1].termios = t;
}

fn lookupPtySlave(idx: u16, out: *[64:0]u8) ?[:0]const u8 {
    if (idx == 0 or idx > MaxPtyDevices) return null;
    g_pty_lock.lock();
    defer g_pty_lock.unlock();
    const e = &g_pty_entries[idx - 1];
    if (!e.active or e.path_len == 0) return null;
    const n: usize = e.path_len;
    @memcpy(out[0..n], e.path_buf[0..n]);
    out[n] = 0;
    return out[0..n :0];
}

fn setSanitizedComm(dst: *[16]u8, path: []const u8) u8 {
    const base = std.fs.path.basename(path);
    const n = @min(base.len, 15);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const ch = base[i];
        dst[i] = if (ch == '(' or ch == ')' or ch == '\n' or ch == '\r' or ch == 0) '_' else ch;
    }
    if (n == 0) {
        dst[0] = 'a';
        dst[1] = 'p';
        dst[2] = 'p';
        return 3;
    }
    return @intCast(n);
}

pub fn allocGlobalSyntheticPid() u32 {
    const pid = g_next_synth_pid.fetchAdd(1, .monotonic);
    const ticks: u64 = @max(@as(u64, 1), @as(u64, @intCast(@divTrunc(profiler.nowNs(), 10_000_000))));
    g_synth_pids_lock.lock();
    defer g_synth_pids_lock.unlock();
    for (&g_synth_pids, 0..) |*slot, idx| {
        if (slot.* == 0) {
            slot.* = pid;
            g_synth_pid_meta[idx] = .{
                .pid = pid,
                .ppid = 1,
                .pgid = pid,
                .start_ticks = ticks,
                .comm_len = 0,
            };
            break;
        }
    }
    return pid;
}

pub fn updateSyntheticPidMeta(pid: u32, ppid: u32, pgid: u32, exe_path: []const u8) void {
    g_synth_pids_lock.lock();
    defer g_synth_pids_lock.unlock();
    for (g_synth_pids, 0..) |slot, idx| {
        if (slot == pid) {
            g_synth_pid_meta[idx].ppid = ppid;
            g_synth_pid_meta[idx].pgid = pgid;
            g_synth_pid_meta[idx].comm_len = setSanitizedComm(&g_synth_pid_meta[idx].comm, exe_path);
            break;
        }
    }
}

pub fn releaseGlobalSyntheticPid(pid: u32) void {
    g_synth_pids_lock.lock();
    defer g_synth_pids_lock.unlock();
    for (&g_synth_pids, 0..) |*slot, idx| {
        if (slot.* == pid) {
            slot.* = 0;
            g_synth_pid_meta[idx] = .{};
        }
    }
}

pub fn isSyntheticPidAlive(pid: u32) bool {
    if (pid < 20000) return false;
    g_synth_pids_lock.lock();
    defer g_synth_pids_lock.unlock();
    for (g_synth_pids) |slot| {
        if (slot == pid) return true;
    }
    return false;
}

fn getSyntheticPidMeta(proc: *const vm_mod.GuestProcess, pid: u32) ?SynthPidEntry {
    g_synth_pids_lock.lock();
    for (g_synth_pids, 0..) |slot, idx| {
        if (slot == pid) {
            const copy = g_synth_pid_meta[idx];
            g_synth_pids_lock.unlock();
            return copy;
        }
    }
    g_synth_pids_lock.unlock();

    if (pid == proc.pid) {
        var entry = SynthPidEntry{
            .pid = proc.pid,
            .ppid = proc.ppid,
            .pgid = proc.pgid,
            .start_ticks = 100,
        };
        entry.comm_len = setSanitizedComm(&entry.comm, proc.exeSlice());
        return entry;
    }
    return null;
}

// ============================================================================
// FD Table, Epoll Watches, Synthetic FDs
// ============================================================================

pub const MaxGuestFds: usize = 512;
pub const MaxEpollWatches: usize = 128;

pub const EpollWatch = struct {
    active: bool = false,
    guest_fd: i32 = -1,
    events: u32 = 0,
    data: u64 = 0,
};

pub const EpollState = struct {
    refs: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),
    count: usize = 0,
    watches: [MaxEpollWatches]EpollWatch = @splat(.{}),

    pub fn clone(self: *const EpollState) ?*EpollState {
        const copy = std.heap.c_allocator.create(EpollState) catch return null;
        copy.* = .{
            .refs = std.atomic.Value(u32).init(1),
            .count = self.count,
            .watches = self.watches,
        };
        return copy;
    }

    pub fn retain(self: *EpollState) *EpollState {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn release(self: *EpollState) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            std.heap.c_allocator.destroy(self);
        }
    }
};

pub const FdKind = enum(u8) {
    empty = 0,
    host_file_or_pipe = 1,
    host_socket = 2,
    synthetic_mem = 3,
    dev_null = 4,
    dev_zero = 5,
    dev_urandom = 6,
    eventfd = 7,
    epoll = 8,
};

pub const GuestFd = struct {
    kind: FdKind = .empty,
    host_fd: c_int = -1,
    write_fd: c_int = -1, // for eventfd pipe write end
    host_owned: bool = false,
    cloexec: bool = false,
    nonblock: bool = false,
    is_dir: bool = false,
    is_tty: bool = false,
    is_pty_master: bool = false,
    is_virtual_pty: bool = false,
    dir_p: ?*fs_util.DIR = null,
    dir_eof: bool = false,
    dir_pos: u64 = 0,
    mem_bytes: ?[]const u8 = null,
    mem_owned: bool = false,
    mem_pos: usize = 0,
    efd_val: u64 = 0,
    efd_sem: bool = false,
    pty_index: u16 = 0,
    tty_ofd: u16 = 0,
    sock_domain: c_int = 2,
    sock_type: c_int = 1,
    epoll: ?*EpollState = null,

    comptime {
        std.debug.assert(@sizeOf(GuestFd) <= 96);
    }
};

pub const GuestFdPath = struct {
    len: u16 = 0,
    buf: [512]u8 = @splat(0),

    pub fn set(self: *GuestFdPath, p: []const u8) void {
        const n = @min(p.len, self.buf.len);
        if (n > 0) @memcpy(self.buf[0..n], p[0..n]);
        self.len = @intCast(n);
    }

    pub fn slice(self: *const GuestFdPath) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const GuestFdTable = struct {
    lock: SpinLock = .{},
    epoll_count: u16 = 0,
    next_tty_ofd: u16 = 1,
    tty_ofd_nonblock: [MaxGuestFds]bool = @splat(false),
    slots: [MaxGuestFds]GuestFd = @splat(.{}),
    paths: [MaxGuestFds]GuestFdPath = @splat(.{}),

    fn resetFdSlot(s: *GuestFd) void {
        s.kind = .empty;
        s.host_fd = -1;
        s.write_fd = -1;
        s.host_owned = false;
        s.cloexec = false;
        s.nonblock = false;
        s.is_dir = false;
        s.is_tty = false;
        s.is_pty_master = false;
        s.is_virtual_pty = false;
        s.dir_p = null;
        s.dir_eof = false;
        s.dir_pos = 0;
        s.mem_bytes = null;
        s.mem_owned = false;
        s.mem_pos = 0;
        s.efd_val = 0;
        s.efd_sem = false;
        s.pty_index = 0;
        s.tty_ofd = 0;
        s.sock_domain = 2;
        s.sock_type = 1;
        s.epoll = null;
    }

    pub fn resetEmpty(self: *GuestFdTable) void {
        self.lock = .{};
        self.epoll_count = 0;
        self.next_tty_ofd = 1;
        self.tty_ofd_nonblock = @splat(false);
        for (&self.slots) |*s| {
            resetFdSlot(s);
        }
        for (&self.paths) |*p| {
            p.len = 0;
        }
    }

    pub fn allocTtyOfdLocked(self: *GuestFdTable, nb: bool) u16 {
        const start: u16 = if (self.next_tty_ofd == 0 or self.next_tty_ofd >= MaxGuestFds) 4 else self.next_tty_ofd;
        var id: u16 = start;
        if (start >= 4) {
            var attempts: usize = 4;
            while (attempts < MaxGuestFds) : (attempts += 1) {
                var in_use = false;
                for (self.slots) |s| {
                    if (s.kind != .empty and s.is_tty and s.tty_ofd == id) {
                        in_use = true;
                        break;
                    }
                }
                if (!in_use) break;
                id = if (id + 1 >= MaxGuestFds) 4 else id + 1;
            }
        }
        self.next_tty_ofd = if (id + 1 >= MaxGuestFds) 4 else id + 1;
        self.tty_ofd_nonblock[id] = nb;
        return id;
    }

    pub fn isSlotNonblockLocked(self: *const GuestFdTable, s: *const GuestFd) bool {
        if (s.is_tty and s.tty_ofd > 0 and s.tty_ofd < MaxGuestFds) {
            return self.tty_ofd_nonblock[s.tty_ofd];
        }
        return s.nonblock;
    }

    pub fn setSlotNonblockLocked(self: *GuestFdTable, s: *GuestFd, nb: bool) void {
        s.nonblock = nb;
        const host_o_nonblock: c_int = if (is_linux) 0o4000 else 0x0004;
        if (s.is_tty) {
            if (s.tty_ofd > 0 and s.tty_ofd < MaxGuestFds) {
                self.tty_ofd_nonblock[s.tty_ofd] = nb;
            }
            if (has_posix_vm and s.pty_index > 0 and (!s.is_virtual_pty or s.is_pty_master) and s.host_fd >= 0) {
                const fl = host_c.fcntl(s.host_fd, 3, @as(c_int, 0));
                if (fl >= 0) {
                    const new_fl = if (nb) (fl | host_o_nonblock) else (fl & ~host_o_nonblock);
                    _ = host_c.fcntl(s.host_fd, 4, new_fl);
                }
            }
            return;
        }
        if (has_posix_vm and (s.kind == .host_file_or_pipe or s.kind == .host_socket) and s.host_fd >= 0) {
            const fl = host_c.fcntl(s.host_fd, 3, @as(c_int, 0));
            if (fl >= 0) {
                const new_fl = if (nb) (fl | host_o_nonblock) else (fl & ~host_o_nonblock);
                _ = host_c.fcntl(s.host_fd, 4, new_fl);
            }
        }
    }

    fn initStdioSlot(slot: *GuestFd, host_fd: c_int, owned: bool, is_tty: bool) void {
        resetFdSlot(slot);
        if (host_fd >= 0) {
            slot.kind = .host_file_or_pipe;
            slot.host_fd = host_fd;
            slot.host_owned = owned;
            slot.is_tty = is_tty;
        } else {
            slot.kind = .dev_null;
        }
    }

    fn copyFdSlotInPlace(dst: *GuestFd, src: *const GuestFd, cloexec_override: ?bool, retain_epoll: bool) bool {
        dst.kind = src.kind;
        dst.host_fd = src.host_fd;
        dst.write_fd = src.write_fd;
        dst.host_owned = src.host_owned;
        dst.cloexec = cloexec_override orelse src.cloexec;
        dst.nonblock = src.nonblock;
        dst.is_dir = src.is_dir;
        dst.is_tty = src.is_tty;
        dst.is_pty_master = src.is_pty_master;
        dst.is_virtual_pty = src.is_virtual_pty;
        dst.dir_p = null;
        dst.dir_eof = src.dir_eof;
        dst.dir_pos = src.dir_pos;
        dst.mem_bytes = src.mem_bytes;
        dst.mem_owned = false;
        dst.mem_pos = src.mem_pos;
        dst.efd_val = src.efd_val;
        dst.efd_sem = src.efd_sem;
        dst.pty_index = src.pty_index;
        dst.tty_ofd = src.tty_ofd;
        dst.sock_domain = src.sock_domain;
        dst.sock_type = src.sock_type;
        dst.epoll = if (retain_epoll) (if (src.epoll) |ep| ep.retain() else null) else null;
        if (has_posix_vm and (src.kind == .host_file_or_pipe or src.kind == .host_socket) and src.host_fd >= 0) {
            const duped = host_c.dup(src.host_fd);
            if (duped < 0) {
                if (dst.epoll) |ep| ep.release();
                resetFdSlot(dst);
                return false;
            }
            dst.host_fd = duped;
            dst.host_owned = true;
            if (src.kind == .host_file_or_pipe and src.write_fd >= 0) {
                const duped_w = host_c.dup(src.write_fd);
                if (duped_w < 0) {
                    _ = host_c.close(duped);
                    if (dst.epoll) |ep| ep.release();
                    resetFdSlot(dst);
                    return false;
                }
                dst.write_fd = duped_w;
            }
        }
        if (src.kind == .eventfd) {
            dst.host_owned = false;
        }
        if (src.mem_owned) {
            if (src.mem_bytes) |mb| {
                if (std.heap.c_allocator.dupe(u8, mb)) |dup_mb| {
                    dst.mem_bytes = dup_mb;
                    dst.mem_owned = true;
                } else |_| {
                    dst.mem_bytes = "";
                    dst.mem_owned = false;
                }
            }
        }
        if (dst.is_pty_master and dst.pty_index > 0) {
            retainPtyMaster(dst.pty_index);
        }
        return true;
    }

    pub fn initStdio(self: *GuestFdTable, stdin_fd: c_int, stdout_fd: c_int, stderr_fd: c_int, own_stdio: bool, is_tty: bool) void {
        self.resetEmpty();
        initStdioSlot(&self.slots[0], stdin_fd, own_stdio and (stdin_fd > 2), is_tty);
        self.paths[0].set(if (is_tty) "/dev/pts/0" else "/dev/stdin");
        initStdioSlot(&self.slots[1], stdout_fd, own_stdio and (stdout_fd > 2) and (stdout_fd != stdin_fd), is_tty);
        self.paths[1].set(if (is_tty) "/dev/pts/0" else "/dev/stdout");
        initStdioSlot(&self.slots[2], stderr_fd, own_stdio and (stderr_fd > 2) and (stderr_fd != stdout_fd) and (stderr_fd != stdin_fd), is_tty);
        self.paths[2].set(if (is_tty) "/dev/pts/0" else "/dev/stderr");
        if (is_tty) {
            // Allocate independent open-file-descriptions for stdin/stdout/stderr so
            // FIONBIO on stdin (and its dup() clones) never turns stdout non-blocking.
            self.slots[0].tty_ofd = self.allocTtyOfdLocked(false);
            self.slots[1].tty_ofd = self.allocTtyOfdLocked(false);
            self.slots[2].tty_ofd = self.allocTtyOfdLocked(false);
        }
    }

    pub fn cloneFrom(self: *GuestFdTable, src: *GuestFdTable) void {
        self.resetEmpty();
        src.lock.lock();
        defer src.lock.unlock();
        self.next_tty_ofd = src.next_tty_ofd;
        self.tty_ofd_nonblock = src.tty_ofd_nonblock;
        var ep_src: [32]*EpollState = undefined;
        var ep_dst: [32]*EpollState = undefined;
        var ep_map_len: usize = 0;
        for (&src.slots, 0..) |*entry, i| {
            if (entry.kind == .empty) continue;
            if (copyFdSlotInPlace(&self.slots[i], entry, null, false)) {
                if (entry.kind == .epoll) {
                    if (entry.epoll) |src_ep| {
                        var mapped: ?*EpollState = null;
                        for (ep_src[0..ep_map_len], 0..) |seen_ep, k| {
                            if (seen_ep == src_ep) {
                                mapped = ep_dst[k].retain();
                                break;
                            }
                        }
                        if (mapped == null) {
                            mapped = src_ep.clone() orelse {
                                closeEntry(&self.slots[i]);
                                continue;
                            };
                            if (ep_map_len < ep_src.len) {
                                ep_src[ep_map_len] = src_ep;
                                ep_dst[ep_map_len] = mapped.?;
                                ep_map_len += 1;
                            }
                        }
                        self.slots[i].epoll = mapped;
                    }
                    self.epoll_count +|= 1;
                }
                self.paths[i].set(src.paths[i].slice());
            }
        }
    }

    pub fn closeEntry(entry: *GuestFd) void {
        if (entry.kind == .empty) return;
        if (entry.dir_p) |dp| {
            _ = fs_util.closedir(dp);
            entry.dir_p = null;
        }
        if (entry.mem_owned) {
            if (entry.mem_bytes) |mb| {
                std.heap.c_allocator.free(mb);
            }
        }
        if (entry.epoll) |ep| {
            ep.release();
            entry.epoll = null;
        }
        if (entry.host_owned) {
            if (has_posix_vm and entry.host_fd >= 0) {
                _ = host_c.close(entry.host_fd);
            }
            if (has_posix_vm and entry.write_fd >= 0) {
                _ = host_c.close(entry.write_fd);
            }
        }
        if (entry.is_pty_master and entry.pty_index > 0) {
            releasePtyMaster(entry.pty_index);
        }
        resetFdSlot(entry);
    }

    pub fn closeAll(self: *GuestFdTable) void {
        self.lock.lock();
        defer self.lock.unlock();
        self.epoll_count = 0;
        for (&self.slots, 0..) |*slot, i| {
            closeEntry(slot);
            self.paths[i].len = 0;
        }
    }

    pub fn closeSlotLocked(self: *GuestFdTable, fd: usize) void {
        const closed_kind = self.slots[fd].kind;
        if (closed_kind == .empty) return;
        closeEntry(&self.slots[fd]);
        self.paths[fd].len = 0;
        if (closed_kind == .epoll) {
            self.epoll_count -|= 1;
            return;
        }
        if (self.epoll_count == 0) return;
        const target_gfd: i32 = @intCast(fd);
        var seen: u16 = 0;
        for (&self.slots) |*s| {
            if (s.kind != .epoll) continue;
            seen += 1;
            if (s.epoll) |ep| {
                var wi: usize = 0;
                while (wi < ep.count) {
                    if (ep.watches[wi].guest_fd == target_gfd) {
                        ep.count -= 1;
                        ep.watches[wi] = ep.watches[ep.count];
                        ep.watches[ep.count] = .{};
                        continue;
                    }
                    wi += 1;
                }
            }
            if (seen >= self.epoll_count) break;
        }
    }

    pub fn getFdPath(self: *GuestFdTable, fd: i32, out: []u8) ?[]const u8 {
        if (fd < 0 or fd >= @as(i32, @intCast(MaxGuestFds))) return null;
        self.lock.lock();
        defer self.lock.unlock();
        const uidx: usize = @intCast(fd);
        if (self.slots[uidx].kind == .empty) return null;
        const p = &self.paths[uidx];
        if (p.len > 0) @memcpy(out[0..p.len], p.buf[0..p.len]);
        return out[0..p.len];
    }

    pub fn allocSlotLocked(self: *GuestFdTable, min_fd: usize) ?i32 {
        var i = min_fd;
        while (i < self.slots.len) : (i += 1) {
            if (self.slots[i].kind == .empty) return @intCast(i);
        }
        return null;
    }

    pub fn getSlotCopy(self: *GuestFdTable, fd: i32) ?GuestFd {
        if (fd < 0 or fd >= @as(i32, @intCast(MaxGuestFds))) return null;
        self.lock.lock();
        defer self.lock.unlock();
        const ufd: usize = @intCast(fd);
        var copy = self.slots[ufd];
        if (copy.kind == .empty) return null;
        copy.nonblock = self.isSlotNonblockLocked(&self.slots[ufd]);
        return copy;
    }

    pub fn dupHostForExec(self: *GuestFdTable, guest_fd: i32, for_write: bool) c_int {
        if (comptime !has_posix_vm) return -1;
        self.lock.lock();
        defer self.lock.unlock();
        if (guest_fd < 0 or guest_fd >= @as(i32, @intCast(MaxGuestFds))) return -1;
        const e = &self.slots[@intCast(guest_fd)];
        switch (e.kind) {
            .host_file_or_pipe, .host_socket => {
                const src_fd = if (for_write and e.kind == .host_file_or_pipe and e.write_fd >= 0) e.write_fd else e.host_fd;
                if (src_fd < 0) return -1;
                const d = host_c.dup(src_fd);
                if (d >= 0) {
                    const fl = host_c.fcntl(d, 3, @as(c_int, 0));
                    if (fl >= 0) _ = host_c.fcntl(d, 4, fl & ~@as(c_int, 0x0004)); // blocking mode for child
                }
                return d;
            },
            .dev_null => {
                return host_c.open("/dev/null", if (for_write) @as(c_int, 1) else @as(c_int, 0));
            },
            else => return host_c.open("/dev/null", if (for_write) @as(c_int, 1) else @as(c_int, 0)),
        }
    }
};

// ============================================================================
// Futex Table (chunked pthread_cond_timedwait for responsiveness + cancel)
// ============================================================================

pub const MaxFutexWaiters = 128;

const FutexWaiter = struct {
    active: bool = false,
    uaddr: u64 = 0,
    bitset: u32 = 0xFFFF_FFFF,
    woken: bool = false,
    cond_init: bool = false,
    cond: HostCond = zero_host_cond,
};

pub const FutexTable = struct {
    mutex_init: bool = false,
    mutex: HostMutex = zero_host_mutex,
    waiters: [MaxFutexWaiters]FutexWaiter = @splat(.{}),

    pub fn init(self: *FutexTable) void {
        if (comptime !has_posix_vm) return;
        self.mutex_init = false;
        self.mutex = zero_host_mutex;
        for (&self.waiters) |*w| {
            w.active = false;
            w.uaddr = 0;
            w.bitset = 0xFFFF_FFFF;
            w.woken = false;
            w.cond_init = false;
            w.cond = zero_host_cond;
        }
        if (host_c.pthread_mutex_init(&self.mutex, null) == 0) {
            self.mutex_init = true;
        }
    }

    pub fn deinit(self: *FutexTable) void {
        if (comptime !has_posix_vm) return;
        if (self.mutex_init) {
            _ = host_c.pthread_mutex_lock(&self.mutex);
            for (&self.waiters) |*w| {
                w.woken = true;
                if (w.cond_init) {
                    _ = host_c.pthread_cond_broadcast(&w.cond);
                    _ = host_c.pthread_cond_destroy(&w.cond);
                    w.cond_init = false;
                }
            }
            _ = host_c.pthread_mutex_unlock(&self.mutex);
            _ = host_c.pthread_mutex_destroy(&self.mutex);
            self.mutex_init = false;
        }
    }

    pub fn wait(
        self: *FutexTable,
        proc: *vm_mod.GuestProcess,
        uaddr: u64,
        expected: u32,
        rel_timeout_ns: ?i64,
        bitset: u32,
    ) i64 {
        if (comptime !has_posix_vm) return -LinuxErr.ENOSYS;
        _ = host_c.pthread_mutex_lock(&self.mutex);
        defer _ = host_c.pthread_mutex_unlock(&self.mutex);

        const cur = proc.memAtomicLoadU32(uaddr) orelse return -LinuxErr.EFAULT;
        if (cur != expected) return -LinuxErr.EAGAIN;

        var slot_opt: ?*FutexWaiter = null;
        for (&self.waiters) |*w| {
            if (!w.active) {
                slot_opt = w;
                break;
            }
        }
        const slot = slot_opt orelse return -LinuxErr.ENOMEM;
        if (!slot.cond_init) {
            _ = host_c.pthread_cond_init(&slot.cond, null);
            slot.cond_init = true;
        }
        slot.active = true;
        slot.uaddr = uaddr;
        slot.bitset = bitset;
        slot.woken = false;
        defer {
            slot.active = false;
            slot.uaddr = 0;
        }

        const start_ns: i64 = @intCast(profiler.nowNs());
        var now_wall: std.c.timespec = undefined;
        while (!slot.woken) {
            if (proc.cancelRequested()) return -LinuxErr.EINTR;
            var wait_ns: i64 = 50_000_000; // 50ms chunks so cancellation/shutdown never hangs
            if (rel_timeout_ns) |rt| {
                const elapsed: i64 = @as(i64, @intCast(profiler.nowNs())) - start_ns;
                const rem = rt - elapsed;
                if (rem <= 0) return -110; // ETIMEDOUT
                wait_ns = @min(wait_ns, rem);
            }
            _ = host_c.clock_gettime(0, &now_wall); // CLOCK_REALTIME = 0
            const total_nsec = @as(i64, now_wall.nsec) + wait_ns;
            const abstime = std.c.timespec{
                .sec = now_wall.sec + @divFloor(total_nsec, 1_000_000_000),
                .nsec = @mod(total_nsec, 1_000_000_000),
            };
            _ = host_c.pthread_cond_timedwait(&slot.cond, &self.mutex, &abstime);
        }
        return 0;
    }

    pub fn wake(self: *FutexTable, uaddr: u64, max_count: u32, bitset: u32) i64 {
        if (comptime !has_posix_vm) return 0;
        _ = host_c.pthread_mutex_lock(&self.mutex);
        defer _ = host_c.pthread_mutex_unlock(&self.mutex);

        var woken: u32 = 0;
        for (&self.waiters) |*w| {
            if (woken >= max_count) break;
            if (w.active and !w.woken and w.uaddr == uaddr and (w.bitset & bitset) != 0) {
                w.woken = true;
                if (w.cond_init) _ = host_c.pthread_cond_signal(&w.cond);
                woken += 1;
            }
        }
        return @intCast(woken);
    }

    pub fn requeue(self: *FutexTable, uaddr1: u64, uaddr2: u64, wake_count: u32, requeue_count: u32) i64 {
        if (comptime !has_posix_vm) return 0;
        _ = host_c.pthread_mutex_lock(&self.mutex);
        defer _ = host_c.pthread_mutex_unlock(&self.mutex);

        var woken: u32 = 0;
        var moved: u32 = 0;
        for (&self.waiters) |*w| {
            if (!w.active or w.woken or w.uaddr != uaddr1) continue;
            if (woken < wake_count) {
                w.woken = true;
                if (w.cond_init) _ = host_c.pthread_cond_signal(&w.cond);
                woken += 1;
            } else if (moved < requeue_count) {
                w.uaddr = uaddr2;
                moved += 1;
            } else break;
        }
        return @intCast(woken);
    }
};

// ============================================================================
// Child Subprocess Registry & Vfork Context
// ============================================================================

pub const MaxChildProcs = 64;

pub const ChildSharedState = struct {
    ref_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),
    pid: u32 = 0,
    pgid: u32 = 0,
    detached: bool = false,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    exit_code: std.atomic.Value(i32) = std.atomic.Value(i32).init(0),
    cancel_flag: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    state_lock: SpinLock = .{},
    parent_table: ?*ChildTable = null,

    pub fn retain(self: *ChildSharedState) *ChildSharedState {
        const prev = self.ref_count.fetchAdd(1, .monotonic);
        std.debug.assert(prev > 0);
        return self;
    }

    pub fn release(self: *ChildSharedState) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            std.heap.c_allocator.destroy(self);
        }
    }

    pub fn finishFromWorker(self: *ChildSharedState, code: i32) void {
        self.exit_code.store(code, .release);
        self.done.store(true, .release);
        releaseGlobalSyntheticPid(self.pid);

        self.state_lock.lock();
        if (self.parent_table) |pt| {
            if (pt.mutex_init) {
                _ = host_c.pthread_mutex_lock(&pt.mutex);
                if (pt.cond_init) _ = host_c.pthread_cond_broadcast(&pt.cond);
                _ = host_c.pthread_mutex_unlock(&pt.mutex);
            }
        }
        self.state_lock.unlock();
    }
};

pub const ChildProc = struct {
    in_use: bool = false,
    pid: u32 = 0,
    pgid: u32 = 0,
    detached: bool = false,
    reaped: bool = false,
    state: ?*ChildSharedState = null,
    thread: ?std.Thread = null,
};

pub const ChildTable = struct {
    mutex_init: bool = false,
    mutex: HostMutex = zero_host_mutex,
    cond_init: bool = false,
    cond: HostCond = zero_host_cond,
    entries: [MaxChildProcs]ChildProc = @splat(.{}),

    pub fn init(self: *ChildTable) void {
        if (comptime !has_posix_vm) return;
        self.mutex_init = false;
        self.mutex = zero_host_mutex;
        self.cond_init = false;
        self.cond = zero_host_cond;
        for (&self.entries) |*e| {
            e.* = .{};
        }
        if (host_c.pthread_mutex_init(&self.mutex, null) == 0) self.mutex_init = true;
        if (host_c.pthread_cond_init(&self.cond, null) == 0) self.cond_init = true;
    }

    pub fn deinitAndJoin(self: *ChildTable) void {
        if (comptime !has_posix_vm) return;
        for (&self.entries) |*e| {
            if (!e.in_use) continue;
            if (e.state) |st| {
                st.state_lock.lock();
                st.parent_table = null;
                st.state_lock.unlock();
                if (e.detached and !st.done.load(.acquire)) {
                    if (e.thread) |t| {
                        t.detach();
                        e.thread = null;
                    }
                    st.release();
                    e.* = .{};
                    continue;
                }
                st.cancel_flag.store(1, .release);
            }
            if (e.thread) |t| {
                t.join();
                e.thread = null;
            }
            if (e.state) |st| {
                if (!st.done.load(.acquire)) releaseGlobalSyntheticPid(e.pid);
                st.release();
            } else {
                releaseGlobalSyntheticPid(e.pid);
            }
            e.* = .{};
        }
        if (self.cond_init) {
            _ = host_c.pthread_cond_destroy(&self.cond);
            self.cond_init = false;
        }
        if (self.mutex_init) {
            _ = host_c.pthread_mutex_destroy(&self.mutex);
            self.mutex_init = false;
        }
    }

    pub fn registerChild(self: *ChildTable, pid: u32, pgid: u32) ?*ChildProc {
        if (!self.mutex_init) return null;
        var retire_thread: ?std.Thread = null;
        var retire_state: ?*ChildSharedState = null;
        defer {
            if (retire_thread) |t| t.join();
            if (retire_state) |old_st| old_st.release();
        }

        const st = std.heap.c_allocator.create(ChildSharedState) catch return null;
        st.* = .{
            .pid = pid,
            .pgid = pgid,
            .parent_table = self,
        };

        _ = host_c.pthread_mutex_lock(&self.mutex);
        defer _ = host_c.pthread_mutex_unlock(&self.mutex);
        for (&self.entries) |*e| {
            if (!e.in_use or e.reaped) {
                if (e.in_use and e.reaped) {
                    retire_thread = e.thread;
                    retire_state = e.state;
                }
                e.* = .{
                    .in_use = true,
                    .pid = pid,
                    .pgid = pgid,
                    .state = st,
                };
                return e;
            }
        }
        std.heap.c_allocator.destroy(st);
        return null;
    }

    pub fn markDetached(self: *ChildTable, child: *ChildProc) void {
        if (!self.mutex_init) return;
        _ = host_c.pthread_mutex_lock(&self.mutex);
        defer _ = host_c.pthread_mutex_unlock(&self.mutex);
        child.detached = true;
        if (child.state) |st| st.detached = true;
    }

    pub fn markDone(self: *ChildTable, child: *ChildProc, code: i32) void {
        _ = self;
        if (child.state) |st| {
            st.finishFromWorker(code);
        }
    }

    pub fn setChildPgid(self: *ChildTable, pid: u32, pgid: u32, parent_pgid: u32) bool {
        if (!self.mutex_init) return false;
        _ = host_c.pthread_mutex_lock(&self.mutex);
        defer _ = host_c.pthread_mutex_unlock(&self.mutex);
        for (&self.entries) |*e| {
            if (!e.in_use or e.reaped) continue;
            if (e.pid == pid) {
                e.pgid = pgid;
                const is_det = (pgid != parent_pgid);
                if (is_det) e.detached = true;
                if (e.state) |st| {
                    st.pgid = pgid;
                    if (is_det) st.detached = true;
                }
                return true;
            }
        }
        return false;
    }

    pub fn signalTargets(self: *ChildTable, proc: *const vm_mod.GuestProcess, tpid: i32, sig: i32) bool {
        if (!self.mutex_init) return false;
        _ = host_c.pthread_mutex_lock(&self.mutex);
        defer _ = host_c.pthread_mutex_unlock(&self.mutex);
        const is_term = (sig == 1 or sig == 2 or sig == 9 or sig == 15);
        var matched = false;
        for (&self.entries) |*e| {
            if (!e.in_use or e.reaped) continue;
            const hit = if (tpid > 0)
                (e.pid == @as(u32, @intCast(tpid)))
            else if (tpid == 0)
                (e.pgid == proc.pgid)
            else if (tpid == -1)
                true
            else blk: {
                const target_pgid: u32 = @truncate(@as(u64, @intCast(-@as(i64, tpid))));
                break :blk (e.pgid == target_pgid or e.pid == target_pgid);
            };
            if (hit) {
                matched = true;
                if (is_term) {
                    if (e.state) |st| st.cancel_flag.store(1, .release);
                }
            }
        }
        return matched;
    }

    pub fn signalAllCancel(self: *ChildTable) void {
        if (!self.mutex_init) return;
        _ = host_c.pthread_mutex_lock(&self.mutex);
        defer _ = host_c.pthread_mutex_unlock(&self.mutex);
        for (&self.entries) |*e| {
            if (e.in_use and !e.reaped and !e.detached) {
                if (e.state) |st| st.cancel_flag.store(1, .release);
            }
        }
    }

    pub fn waitChild(self: *ChildTable, proc: *vm_mod.GuestProcess, target_pid: i32, options: u32) struct { rc: i64, status: i32 } {
        if (comptime !has_posix_vm) return .{ .rc = -LinuxErr.ECHILD, .status = 0 };
        const WNOHANG: u32 = 1;
        const WNOWAIT: u32 = 0x0100_0000;
        const nohang = (options & WNOHANG) != 0;
        const nowait = (options & WNOWAIT) != 0;

        _ = host_c.pthread_mutex_lock(&self.mutex);
        defer _ = host_c.pthread_mutex_unlock(&self.mutex);

        while (true) {
            var has_matching = false;
            for (&self.entries) |*e| {
                if (!e.in_use or e.reaped) continue;
                const matches = (target_pid == -1) or
                    (target_pid == 0 and e.pgid == proc.pgid) or
                    (target_pid > 0 and e.pid == @as(u32, @intCast(target_pid))) or
                    (target_pid < -1 and e.pgid == @as(u32, @truncate(@as(u64, @intCast(-@as(i64, target_pid))))));
                if (!matches) continue;
                has_matching = true;
                if (e.state) |st| {
                    if (st.done.load(.acquire)) {
                        const c = st.exit_code.load(.acquire);
                        const wstatus: i32 = (c & 0xFF) << 8;
                        const cpid = e.pid;
                        if (!nowait) e.reaped = true;
                        return .{ .rc = @intCast(cpid), .status = wstatus };
                    }
                }
            }
            if (!has_matching) return .{ .rc = -LinuxErr.ECHILD, .status = 0 };
            if (nohang) return .{ .rc = 0, .status = 0 };
            if (proc.cancelRequested()) {
                for (&self.entries) |*e| {
                    if (e.in_use and !e.reaped and !e.detached) {
                        if (e.state) |st| st.cancel_flag.store(1, .release);
                    }
                }
                return .{ .rc = -LinuxErr.EINTR, .status = 0 };
            }

            var now_wall: std.c.timespec = undefined;
            _ = host_c.clock_gettime(0, &now_wall);
            const total_nsec = @as(i64, now_wall.nsec) + 50_000_000;
            const abstime = std.c.timespec{
                .sec = now_wall.sec + @divFloor(total_nsec, 1_000_000_000),
                .nsec = @mod(total_nsec, 1_000_000_000),
            };
            _ = host_c.pthread_cond_timedwait(&self.cond, &self.mutex, &abstime);
        }
    }
};

pub const VforkState = struct {
    fd_table: GuestFdTable = .{},
    cwd_len: usize = 0,
    cwd_buf: [512]u8 = @splat(0),
    sigactions: [64][32]u8 = @splat(@splat(0)),
    set_own_pgid: bool = false,
    setsid_called: bool = false,
    explicit_pgid: u32 = 0,
    completed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    result_pid: i64 = 0,
    mutex: HostMutex = zero_host_mutex,
    cond: HostCond = zero_host_cond,

    pub fn initInPlace(self: *VforkState) void {
        self.fd_table.resetEmpty();
        self.cwd_len = 0;
        @memset(&self.cwd_buf, 0);
        for (&self.sigactions) |*sa| @memset(sa, 0);
        self.set_own_pgid = false;
        self.setsid_called = false;
        self.explicit_pgid = 0;
        self.completed = std.atomic.Value(bool).init(false);
        self.result_pid = 0;
        self.mutex = zero_host_mutex;
        self.cond = zero_host_cond;
    }
};

// ============================================================================
// VFS Path Translation & Synthetic /proc, /sys, /etc Files
// ============================================================================

fn lexCleanPath(raw: []const u8, out_buf: *[1024]u8) ?[]const u8 {
    if (raw.len == 0) return null;
    var segs: [96][]const u8 = undefined;
    var seg_n: usize = 0;
    const is_abs = (raw[0] == '/');

    var it = std.mem.tokenizeScalar(u8, raw, '/');
    while (it.next()) |comp| {
        if (std.mem.eql(u8, comp, ".")) continue;
        if (std.mem.eql(u8, comp, "..")) {
            if (seg_n > 0) seg_n -= 1;
            continue;
        }
        if (seg_n < segs.len) {
            segs[seg_n] = comp;
            seg_n += 1;
        }
    }

    var pos: usize = 0;
    if (is_abs) {
        out_buf[0] = '/';
        pos = 1;
    } else if (seg_n == 0) {
        out_buf[0] = '.';
        return out_buf[0..1];
    }

    for (segs[0..seg_n], 0..) |seg, idx| {
        if (idx > 0) {
            if (pos + 1 >= out_buf.len) return null;
            out_buf[pos] = '/';
            pos += 1;
        }
        if (pos + seg.len >= out_buf.len) return null;
        @memcpy(out_buf[pos .. pos + seg.len], seg);
        pos += seg.len;
    }
    return out_buf[0..pos];
}

const VfsTarget = union(enum) {
    host: [:0]const u8,
    synthetic_bytes: []const u8,
    synthetic_exec,
    dev_null,
    dev_zero,
    dev_urandom,
    dev_tty,
    dev_ptmx,
    dev_pts_n: u16,
    guest_dup_fd: u16,
    proc_self_exe,
    proc_self_maps,
    proc_self_link: u32,
    proc_dir: u32,
    proc_pid_stat: u32,
    proc_pid_status: u32,
    proc_pid_cmdline: u32,
};

fn formatProcStatAlloc(proc: *const vm_mod.GuestProcess, pid: u32, alloc: std.mem.Allocator) ![]u8 {
    const meta = getSyntheticPidMeta(proc, pid) orelse SynthPidEntry{
        .pid = pid,
        .ppid = proc.ppid,
        .pgid = proc.pgid,
        .start_ticks = 100,
    };
    const comm: []const u8 = if (meta.comm_len > 0) meta.comm[0..meta.comm_len] else "app";
    return std.fmt.allocPrint(
        alloc,
        "{d} ({s}) S {d} {d} {d} 0 -1 4194304 0 0 0 0 1 1 0 0 20 0 1 0 {d} 67108864 4096 18446744073709551615 0 0 0 0 0 0 0 0 0 0 0 0 17 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n",
        .{ pid, comm, meta.ppid, meta.pgid, meta.pgid, meta.start_ticks },
    );
}

fn formatProcStatusAlloc(proc: *const vm_mod.GuestProcess, pid: u32, alloc: std.mem.Allocator) ![]u8 {
    const meta = getSyntheticPidMeta(proc, pid) orelse SynthPidEntry{
        .pid = pid,
        .ppid = proc.ppid,
        .pgid = proc.pgid,
        .start_ticks = 100,
    };
    const comm: []const u8 = if (meta.comm_len > 0) meta.comm[0..meta.comm_len] else "app";
    return std.fmt.allocPrint(
        alloc,
        "Name:\t{s}\nState:\tS (sleeping)\nTgid:\t{d}\nPid:\t{d}\nPPid:\t{d}\nUid:\t1000\t1000\t1000\t1000\nGid:\t1000\t1000\t1000\t1000\n",
        .{ comm, pid, pid, meta.ppid },
    );
}

fn formatProcCmdlineAlloc(proc: *const vm_mod.GuestProcess, pid: u32, alloc: std.mem.Allocator) ![]u8 {
    const meta = getSyntheticPidMeta(proc, pid);
    const name: []const u8 = if (pid == proc.pid)
        proc.exeSlice()
    else if (meta) |m|
        (if (m.comm_len > 0) m.comm[0..m.comm_len] else "app")
    else
        "app";
    return std.fmt.allocPrint(alloc, "{s}\x00", .{name});
}

fn isAllAsciiDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| {
        if (ch < '0' or ch > '9') return false;
    }
    return true;
}

fn activeCwd(proc: *vm_mod.GuestProcess, thr: *vm_mod.GuestThread) []const u8 {
    if (thr.vfork_state) |vf| {
        if (vf.cwd_len > 0) return vf.cwd_buf[0..vf.cwd_len];
    }
    return proc.cwdSlice();
}

fn activeFdTable(proc: *vm_mod.GuestProcess, thr: *vm_mod.GuestThread) *GuestFdTable {
    if (thr.vfork_state) |vf| return &vf.fd_table;
    return &proc.fd_table;
}

fn docsClean() []const u8 {
    const docs = bundle.getDocumentsRoot();
    if (docs.len > 1 and docs[docs.len - 1] == '/') return docs[0 .. docs.len - 1];
    return docs;
}

fn resolveVfsTarget(
    proc: *vm_mod.GuestProcess,
    thr: *vm_mod.GuestThread,
    dirfd: i32,
    raw_path: []const u8,
    host_z_buf: *[1024]u8,
    guest_clean_buf: *[1024]u8,
) ?VfsTarget {
    if (raw_path.len == 0) return null;

    var combined_buf: [2048]u8 = undefined;
    var combined: []const u8 = raw_path;
    if (raw_path[0] != '/') {
        var base: []const u8 = activeCwd(proc, thr);
        const AT_FDCWD: i32 = -100;
        var dir_path_buf: [1024]u8 = undefined;
        if (dirfd != AT_FDCWD) {
            const fdt = activeFdTable(proc, thr);
            const sp = fdt.getFdPath(dirfd, &dir_path_buf) orelse return null;
            if (sp.len > 0) base = sp;
        }
        if (std.mem.eql(u8, base, "/")) {
            combined = std.fmt.bufPrint(&combined_buf, "/{s}", .{raw_path}) catch return null;
        } else {
            combined = std.fmt.bufPrint(&combined_buf, "{s}/{s}", .{ base, raw_path }) catch return null;
        }
    }

    const clean = lexCleanPath(combined, guest_clean_buf) orelse return null;

    if (std.mem.eql(u8, clean, "/dev/null")) return .dev_null;
    if (std.mem.eql(u8, clean, "/dev/zero")) return .dev_zero;
    if (std.mem.eql(u8, clean, "/dev/urandom") or std.mem.eql(u8, clean, "/dev/random")) return .dev_urandom;
    if (std.mem.eql(u8, clean, "/dev/tty") or std.mem.eql(u8, clean, "/dev/pts/0")) return .dev_tty;
    if (std.mem.eql(u8, clean, "/dev/ptmx") or std.mem.eql(u8, clean, "/dev/pts/ptmx")) return .dev_ptmx;
    if (std.mem.eql(u8, clean, "/dev/pts")) return .{ .proc_dir = 0 };
    if (std.mem.startsWith(u8, clean, "/dev/pts/")) {
        const tail = clean["/dev/pts/".len..];
        if (tail.len > 0 and isAllAsciiDigits(tail)) {
            if (std.fmt.parseInt(u16, tail, 10)) |pty_n| {
                if (pty_n >= 1 and pty_n <= MaxPtyDevices) return .{ .dev_pts_n = pty_n };
            } else |_| {}
        }
    }
    if (std.mem.eql(u8, clean, "/dev/stdin")) return .{ .guest_dup_fd = 0 };
    if (std.mem.eql(u8, clean, "/dev/stdout")) return .{ .guest_dup_fd = 1 };
    if (std.mem.eql(u8, clean, "/dev/stderr")) return .{ .guest_dup_fd = 2 };
    if (std.mem.eql(u8, clean, "/proc")) return .{ .proc_dir = 0 };
    if (std.mem.startsWith(u8, clean, "/proc/")) {
        const after_proc = clean["/proc/".len..];
        const slash_opt = std.mem.indexOfScalar(u8, after_proc, '/');
        const pid_seg = if (slash_opt) |si| after_proc[0..si] else after_proc;
        const rest = if (slash_opt) |si| after_proc[si..] else "";
        const is_self = std.mem.eql(u8, pid_seg, "self") or std.mem.eql(u8, pid_seg, "thread-self");
        if (is_self or isAllAsciiDigits(pid_seg)) {
            const pid_val: u32 = if (is_self) proc.pid else (std.fmt.parseInt(u32, pid_seg, 10) catch return null);
            const alive = is_self or (pid_val == proc.pid) or isSyntheticPidAlive(pid_val);
            if (!alive) return null;
            if (rest.len == 0) return if (is_self) .{ .proc_self_link = pid_val } else .{ .proc_dir = pid_val };
            if (std.mem.eql(u8, rest, "/exe")) return .proc_self_exe;
            if (std.mem.eql(u8, rest, "/maps")) return .proc_self_maps;
            if (std.mem.eql(u8, rest, "/stat")) return .{ .proc_pid_stat = pid_val };
            if (std.mem.eql(u8, rest, "/status")) return .{ .proc_pid_status = pid_val };
            if (std.mem.eql(u8, rest, "/cmdline")) return .{ .proc_pid_cmdline = pid_val };
            if (std.mem.startsWith(u8, rest, "/fd/") and (is_self or pid_val == proc.pid)) {
                const tail = rest["/fd/".len..];
                if (tail.len > 0 and std.mem.indexOfScalar(u8, tail, '/') == null) {
                    if (std.fmt.parseInt(u16, tail, 10)) |fd_num| {
                        if (fd_num < MaxGuestFds) return .{ .guest_dup_fd = fd_num };
                    } else |_| {}
                }
            }
            return null;
        }
    }
    const has_host_crypto = (builtin.cpu.arch == .aarch64) and
        std.Target.aarch64.featureSetHas(builtin.cpu.features, .aes) and
        std.Target.aarch64.featureSetHas(builtin.cpu.features, .sha2);
    if (std.mem.eql(u8, clean, "/proc/cpuinfo")) return .{ .synthetic_bytes = if (has_host_crypto)
        "processor\t: 0\nBogoMIPS\t: 48.00\nFeatures\t: fp asimd aes pmull sha2 atomics crc32\n\nprocessor\t: 1\nprocessor\t: 2\nprocessor\t: 3\n"
    else
        "processor\t: 0\nBogoMIPS\t: 48.00\nFeatures\t: fp asimd atomics crc32\n\nprocessor\t: 1\nprocessor\t: 2\nprocessor\t: 3\n" };
    if (std.mem.eql(u8, clean, "/proc/stat")) return .{ .synthetic_bytes = "cpu  100 0 100 10000 0 0 0 0 0 0\n" };
    if (std.mem.eql(u8, clean, "/proc/meminfo")) return .{ .synthetic_bytes = "MemTotal:        4194304 kB\nMemFree:         2097152 kB\nMemAvailable:    2097152 kB\n" };
    if (std.mem.eql(u8, clean, "/proc/sys/kernel/osrelease")) return .{ .synthetic_bytes = "6.6.0-lightning\n" };
    if (std.mem.eql(u8, clean, "/proc/sys/kernel/hostname")) return .{ .synthetic_bytes = "lightning-ios\n" };
    if (std.mem.eql(u8, clean, "/proc/sys/kernel/unprivileged_userns_clone")) return .{ .synthetic_bytes = "0\n" };
    if (std.mem.eql(u8, clean, "/proc/sys/user/max_user_namespaces")) return .{ .synthetic_bytes = "0\n" };
    if (std.mem.eql(u8, clean, "/proc/sys/kernel/pid_max")) return .{ .synthetic_bytes = "4194304\n" };
    if (std.mem.eql(u8, clean, "/proc/sys/kernel/ngroups_max")) return .{ .synthetic_bytes = "65536\n" };
    if (std.mem.eql(u8, clean, "/proc/sys/net/core/somaxconn")) return .{ .synthetic_bytes = "4096\n" };
    if (std.mem.eql(u8, clean, "/proc/sys/vm/overcommit_memory")) return .{ .synthetic_bytes = "0\n" };
    if (std.mem.eql(u8, clean, "/sys/kernel/mm/transparent_hugepage/enabled")) return .{ .synthetic_bytes = "[never] always madvise\n" };
    if (std.mem.eql(u8, clean, "/sys/devices/system/cpu/online")) return .{ .synthetic_bytes = "0-3\n" };

    const docs = docsClean();
    if (std.mem.eql(u8, clean, "/home/mobile") or std.mem.eql(u8, clean, "/root")) {
        return .{ .host = bundle.bufPrintZ(host_z_buf, "{s}", .{docs}) catch return null };
    }
    if (std.mem.startsWith(u8, clean, "/home/mobile/")) {
        const tail = clean["/home/mobile/".len..];
        return .{ .host = bundle.bufPrintZ(host_z_buf, "{s}/{s}", .{ docs, tail }) catch return null };
    }
    if (std.mem.startsWith(u8, clean, "/root/")) {
        const tail = clean["/root/".len..];
        return .{ .host = bundle.bufPrintZ(host_z_buf, "{s}/{s}", .{ docs, tail }) catch return null };
    }

    // Overlay `/etc`, `/lib`, `/tmp`, `/var/tmp`, `/bin`, `/usr/bin`, `/usr/local/bin` onto `<Documents>/.linux-root` when seeded
    const is_linux_overlay = std.mem.eql(u8, clean, "/etc") or std.mem.startsWith(u8, clean, "/etc/") or
        std.mem.eql(u8, clean, "/lib") or std.mem.startsWith(u8, clean, "/lib/") or
        std.mem.eql(u8, clean, "/tmp") or std.mem.startsWith(u8, clean, "/tmp/") or
        std.mem.eql(u8, clean, "/var/tmp") or std.mem.startsWith(u8, clean, "/var/tmp/") or
        std.mem.eql(u8, clean, "/bin") or std.mem.startsWith(u8, clean, "/bin/") or
        std.mem.eql(u8, clean, "/usr/bin") or std.mem.startsWith(u8, clean, "/usr/bin/") or
        std.mem.eql(u8, clean, "/usr/local/bin") or std.mem.startsWith(u8, clean, "/usr/local/bin/");

    var has_linux_root = false;
    if (is_linux_overlay) {
        var root_probe: [1024]u8 = undefined;
        if (bundle.bufPrintZ(&root_probe, "{s}/.linux-root", .{docs})) |rz| {
            has_linux_root = fs_util.isDirectoryOnDisk(rz.ptr);
            if (has_linux_root) {
                const mapped = bundle.bufPrintZ(host_z_buf, "{s}/.linux-root{s}", .{ docs, clean }) catch return null;
                if (bundle.fileExistsZ(mapped.ptr) or
                    std.mem.startsWith(u8, clean, "/tmp") or
                    std.mem.startsWith(u8, clean, "/var/tmp") or
                    std.mem.startsWith(u8, clean, "/etc/") or
                    std.mem.eql(u8, clean, "/bin") or
                    std.mem.eql(u8, clean, "/usr/bin") or
                    std.mem.eql(u8, clean, "/usr/local/bin"))
                {
                    return .{ .host = mapped };
                }
            }
        } else |_| {}
    }

    const bin_child_name: ?[]const u8 = if (std.mem.startsWith(u8, clean, "/bin/"))
        clean["/bin/".len..]
    else if (std.mem.startsWith(u8, clean, "/usr/bin/"))
        clean["/usr/bin/".len..]
    else if (std.mem.startsWith(u8, clean, "/usr/local/bin/"))
        clean["/usr/local/bin/".len..]
    else
        null;

    if (bin_child_name) |bname| {
        if (bname.len > 0 and std.mem.indexOfScalar(u8, bname, '/') == null) {
            if (bundle.bufPrintZ(host_z_buf, "{s}/.local/bin/{s}", .{ docs, bname })) |local_mapped| {
                if (bundle.fileExistsZ(local_mapped.ptr)) return .{ .host = local_mapped };
            } else |_| {}
            if (proc.can_exec_fn) |check_fn| {
                if (check_fn(clean) or check_fn(bname)) return .synthetic_exec;
            } else if (std.mem.eql(u8, bname, "sh") or
                std.mem.eql(u8, bname, "zsh") or
                std.mem.eql(u8, bname, "bash") or
                std.mem.eql(u8, bname, "dash") or
                std.mem.eql(u8, bname, "ls") or
                std.mem.eql(u8, bname, "env"))
            {
                return .synthetic_exec;
            }
            if (has_linux_root) return null;
        }
    }

    return .{ .host = bundle.bufPrintZ(host_z_buf, "{s}", .{clean}) catch return null };
}

fn linuxMakeDev(maj: u32, min: u32) u64 {
    return ((@as(u64, maj & 0xffff_f000) << 32) |
        (@as(u64, maj & 0x0000_0fff) << 8) |
        (@as(u64, min & 0xffff_ff00) << 12) |
        @as(u64, min & 0x0000_00ff));
}

fn linuxDevMajor(dev: u64) u32 {
    return @truncate(((dev >> 8) & 0x0fff) | ((dev >> 32) & ~@as(u64, 0x0fff)));
}

fn linuxDevMinor(dev: u64) u32 {
    return @truncate((dev & 0xff) | ((dev >> 12) & ~@as(u64, 0xff)));
}

fn hostUnsignedBitsToU64(val: anytype) u64 {
    const U = @Int(.unsigned, @bitSizeOf(@TypeOf(val)));
    return @intCast(@as(U, @bitCast(val)));
}

fn clampIntToI64(val: anytype) i64 {
    const v: i128 = @intCast(val);
    return @intCast(std.math.clamp(v, std.math.minInt(i64), std.math.maxInt(i64)));
}

fn hostDevToLinux(dev: anytype) u64 {
    const raw = hostUnsignedBitsToU64(dev);
    if (comptime is_darwin) {
        const raw32: u32 = @truncate(raw);
        const maj: u32 = (raw32 >> 24) & 0xff;
        const min: u32 = raw32 & 0x00ff_ffff;
        return linuxMakeDev(maj, min);
    }
    return raw;
}

fn hostStatToLinuxStatArm64(st: std.c.Stat) LinuxStatArm64 {
    if (comptime !has_posix_vm or is_linux) return .{};
    const mt = st.mtime();
    const at = st.atime();
    const ct = st.ctime();
    return .{
        .st_dev = hostDevToLinux(st.dev),
        .st_ino = hostUnsignedBitsToU64(st.ino),
        .st_mode = @truncate(hostUnsignedBitsToU64(st.mode)),
        .st_nlink = @intCast(@min(hostUnsignedBitsToU64(st.nlink), std.math.maxInt(u32))),
        .st_uid = 1000,
        .st_gid = 1000,
        .st_rdev = hostDevToLinux(st.rdev),
        .st_size = @max(clampIntToI64(st.size), 0),
        .st_blksize = 4096,
        .st_blocks = @max(clampIntToI64(st.blocks), 0),
        .st_atime_sec = clampIntToI64(at.sec),
        .st_atime_nsec = std.math.clamp(clampIntToI64(at.nsec), 0, 999_999_999),
        .st_mtime_sec = clampIntToI64(mt.sec),
        .st_mtime_nsec = std.math.clamp(clampIntToI64(mt.nsec), 0, 999_999_999),
        .st_ctime_sec = clampIntToI64(ct.sec),
        .st_ctime_nsec = std.math.clamp(clampIntToI64(ct.nsec), 0, 999_999_999),
    };
}

fn fillLinuxStatFromHost(host_z: [*:0]const u8, host_fd: c_int, follow_symlink: bool, use_fd: bool) ?LinuxStatArm64 {
    if (comptime !has_posix_vm or is_linux) return null;
    var st: std.c.Stat = undefined;
    const rc = if (use_fd)
        std.c.fstat(host_fd, &st)
    else if (follow_symlink)
        std.c.fstatat(std.c.AT.FDCWD, host_z, &st, 0)
    else
        std.c.fstatat(std.c.AT.FDCWD, host_z, &st, std.c.AT.SYMLINK_NOFOLLOW);
    if (rc != 0) return null;

    return hostStatToLinuxStatArm64(st);
}

fn fillLinuxStatGeneric(host_z: [*:0]const u8, host_fd: c_int, follow_symlink: bool, use_fd: bool) ?LinuxStatArm64 {
    if (comptime is_darwin) {
        return fillLinuxStatFromHost(host_z, host_fd, follow_symlink, use_fd);
    } else if (comptime is_linux) {
        if (!use_fd) {
            var stx: std.os.linux.Statx = undefined;
            const flags: u32 = if (follow_symlink) 0 else 0x100;
            if (std.os.linux.statx(std.os.linux.AT.FDCWD, host_z, flags, @bitCast(@as(u32, 0x07ff)), &stx) != 0) return null;
            return .{
                .st_dev = linuxMakeDev(stx.dev_major, stx.dev_minor),
                .st_ino = stx.ino,
                .st_mode = stx.mode,
                .st_nlink = stx.nlink,
                .st_uid = stx.uid,
                .st_gid = stx.gid,
                .st_rdev = linuxMakeDev(stx.rdev_major, stx.rdev_minor),
                .st_size = clampIntToI64(stx.size),
                .st_blocks = clampIntToI64(stx.blocks),
                .st_atime_sec = stx.atime.sec,
                .st_atime_nsec = stx.atime.nsec,
                .st_mtime_sec = stx.mtime.sec,
                .st_mtime_nsec = stx.mtime.nsec,
                .st_ctime_sec = stx.ctime.sec,
                .st_ctime_nsec = stx.ctime.nsec,
            };
        }
        return .{ .st_mode = 0o100644 };
    }
    return null;
}

fn statToStatx(st: LinuxStatArm64) LinuxStatx {
    return .{
        .stx_mask = 0x07FF,
        .stx_blksize = @intCast(std.math.clamp(st.st_blksize, 512, 1024 * 1024)),
        .stx_nlink = st.st_nlink,
        .stx_uid = st.st_uid,
        .stx_gid = st.st_gid,
        .stx_mode = @truncate(st.st_mode),
        .stx_ino = st.st_ino,
        .stx_size = @intCast(@max(st.st_size, 0)),
        .stx_blocks = @intCast(@max(st.st_blocks, 0)),
        .stx_atime_sec = st.st_atime_sec,
        .stx_atime_nsec = @intCast(std.math.clamp(st.st_atime_nsec, 0, 999_999_999)),
        .stx_ctime_sec = st.st_ctime_sec,
        .stx_ctime_nsec = @intCast(std.math.clamp(st.st_ctime_nsec, 0, 999_999_999)),
        .stx_mtime_sec = st.st_mtime_sec,
        .stx_mtime_nsec = @intCast(std.math.clamp(st.st_mtime_nsec, 0, 999_999_999)),
        .stx_rdev_major = linuxDevMajor(st.st_rdev),
        .stx_rdev_minor = linuxDevMinor(st.st_rdev),
        .stx_dev_major = linuxDevMajor(st.st_dev),
        .stx_dev_minor = linuxDevMinor(st.st_dev),
    };
}

// ============================================================================
// Socket Address & Sockopt Helpers
// ============================================================================

fn guestFamilyToHost(fam: u16) c_int {
    if (is_darwin and fam == 10) return 30; // AF_INET6: Linux 10 -> Darwin 30
    return @intCast(fam);
}

fn hostFamilyToGuest(fam: u16) u16 {
    if (is_darwin and fam == 30) return 10;
    return fam;
}

const PreparedSockAddr = struct {
    hbuf: [256]u8 = @splat(0),
    hlen: u32 = 0,
    chdir_dir_buf: [1024]u8 = undefined,
    chdir_dir_len: usize = 0,
};

const SockChdirGuard = struct {
    active: bool = false,
    saved_fd: c_int = -1,
    err_rc: i64 = 0,
};

fn enterSockChdir(prep: *const PreparedSockAddr) SockChdirGuard {
    if (comptime !has_posix_vm) return .{};
    if (prep.chdir_dir_len == 0) return .{};
    g_unix_chdir_lock.lock();
    const saved = host_c.open(".", 0);
    if (saved < 0) {
        const err = std.c._errno().*;
        g_unix_chdir_lock.unlock();
        return .{ .err_rc = darwinErrnoToLinux(err) };
    }
    const dir_z: [*:0]const u8 = @ptrCast(&prep.chdir_dir_buf);
    if (host_c.chdir(dir_z) != 0) {
        const err = std.c._errno().*;
        _ = host_c.close(saved);
        g_unix_chdir_lock.unlock();
        return .{ .err_rc = darwinErrnoToLinux(err) };
    }
    return .{ .active = true, .saved_fd = saved };
}

fn leaveSockChdir(guard: SockChdirGuard) void {
    if (comptime !has_posix_vm) return;
    if (!guard.active) return;
    if (guard.saved_fd >= 0) {
        _ = host_c.fchdir(guard.saved_fd);
        _ = host_c.close(guard.saved_fd);
    }
    g_unix_chdir_lock.unlock();
}

fn prepareHostSockAddr(
    proc: *vm_mod.GuestProcess,
    thr: *vm_mod.GuestThread,
    addr_ptr: u64,
    addr_len: u32,
    out: *PreparedSockAddr,
) i64 {
    if (addr_len < 2 or addr_len > 256) return -LinuxErr.EINVAL;
    var raw: [256]u8 = @splat(0);
    if (!proc.memReadBytes(addr_ptr, raw[0..addr_len])) return -LinuxErr.EFAULT;

    const l_fam = std.mem.readInt(u16, raw[0..2], .little);
    const h_fam = guestFamilyToHost(l_fam);
    if (comptime !is_darwin) {
        @memcpy(out.hbuf[0..addr_len], raw[0..addr_len]);
        std.mem.writeInt(u16, out.hbuf[0..2], @intCast(h_fam), .little);
        out.hlen = addr_len;
        return 0;
    }

    if (l_fam == 2 and addr_len >= 16) { // AF_INET
        @memcpy(out.hbuf[0..16], raw[0..16]);
        out.hbuf[0] = 16;
        out.hbuf[1] = 2;
        out.hlen = 16;
        return 0;
    } else if (l_fam == 10 and addr_len >= 28) { // AF_INET6
        @memcpy(out.hbuf[0..28], raw[0..28]);
        out.hbuf[0] = 28;
        out.hbuf[1] = 30;
        out.hlen = 28;
        return 0;
    } else if (l_fam == 1) { // AF_UNIX
        const path_bytes = std.mem.sliceTo(raw[2..addr_len], 0);
        if (path_bytes.len > 0 and path_bytes[0] != 0) {
            var clean_buf: [1024]u8 = undefined;
            var host_z_buf: [1024]u8 = undefined;
            const target = resolveVfsTarget(proc, thr, -100, path_bytes, &host_z_buf, &clean_buf);
            const final_path: []const u8 = if (target) |t| switch (t) {
                .host => |hz| hz,
                else => path_bytes,
            } else path_bytes;

            var sock_path = final_path;
            // Darwin sockaddr_un.sun_path is limited to 104 bytes (103 + NUL); chdir+relative bypasses it cleanly.
            if (final_path.len > 103) {
                const dir = std.fs.path.dirname(final_path) orelse ".";
                const base = std.fs.path.basename(final_path);
                if (base.len == 0 or base.len > 103 or dir.len + 1 > out.chdir_dir_buf.len) {
                    return -LinuxErr.ENAMETOOLONG;
                }
                @memcpy(out.chdir_dir_buf[0..dir.len], dir);
                out.chdir_dir_buf[dir.len] = 0;
                out.chdir_dir_len = dir.len;
                sock_path = base;
            }
            out.hbuf[1] = 1;
            @memcpy(out.hbuf[2 .. 2 + sock_path.len], sock_path);
            out.hbuf[2 + sock_path.len] = 0;
            const total: u8 = @intCast(2 + sock_path.len + 1);
            out.hbuf[0] = total;
            out.hlen = total;
            return 0;
        }
        out.hbuf[0] = @intCast(@min(addr_len, 106));
        out.hbuf[1] = 1;
        @memcpy(out.hbuf[2..addr_len], raw[2..addr_len]);
        out.hlen = @min(addr_len, 106);
        return 0;
    }
    @memcpy(out.hbuf[0..addr_len], raw[0..addr_len]);
    out.hbuf[0] = @intCast(@min(addr_len, 255));
    out.hbuf[1] = @truncate(@as(u16, @intCast(h_fam)));
    out.hlen = addr_len;
    return 0;
}

fn hostSockAddrToGuest(proc: *vm_mod.GuestProcess, host_buf: []const u8, guest_addr_ptr: u64, guest_len_ptr: u64) i64 {
    if (guest_addr_ptr == 0 or guest_len_ptr == 0) return 0;
    const cap = proc.memReadU32(guest_len_ptr) orelse return -LinuxErr.EFAULT;
    var out: [256]u8 = @splat(0);
    var l_len: u32 = @intCast(@min(host_buf.len, 256));
    if (l_len >= 2) {
        @memcpy(out[0..l_len], host_buf[0..l_len]);
        if (comptime is_darwin) {
            const h_fam: u16 = host_buf[1];
            const g_fam = hostFamilyToGuest(h_fam);
            std.mem.writeInt(u16, out[0..2], g_fam, .little);
            if (g_fam == 1) {
                const path_slice = if (l_len > 2) std.mem.sliceTo(host_buf[2..l_len], 0) else "";
                @memset(out[2..], 0);
                if (path_slice.len == 0) {
                    l_len = 2; // unnamed AF_UNIX socketpair/bound-less endpoint
                } else {
                    const pn = @min(path_slice.len, out.len - 3);
                    @memcpy(out[2 .. 2 + pn], path_slice[0..pn]);
                    out[2 + pn] = 0;
                    l_len = @intCast(2 + pn + 1);
                }
            } else if (g_fam == 2) {
                l_len = 16;
            } else if (g_fam == 10) {
                l_len = 28;
            }
        }
    }
    const write_n = @min(cap, l_len);
    if (write_n > 0 and !proc.memWriteBytes(guest_addr_ptr, out[0..write_n])) return -LinuxErr.EFAULT;
    if (!proc.memWriteU32(guest_len_ptr, l_len)) return -LinuxErr.EFAULT;
    return 0;
}

// ============================================================================
// Subprocess Fork/Exec Spawn Runner
// ============================================================================

const ChildHookCtx = struct {
    child_state: *ChildSharedState,
    hook_fn: ?ShellExecHookFn,
    cwd: []u8,
    prog: []u8,
    argv: [][]const u8,
    envp: [][]const u8,
    stdin_fd: c_int,
    stdout_fd: c_int,
    stderr_fd: c_int,
};

fn freeChildHookCtx(ctx: *ChildHookCtx) void {
    const a = std.heap.c_allocator;
    ctx.child_state.release();
    a.free(ctx.cwd);
    a.free(ctx.prog);
    for (ctx.argv) |s| a.free(s);
    a.free(ctx.argv);
    for (ctx.envp) |s| a.free(s);
    a.free(ctx.envp);
    a.destroy(ctx);
}

fn childHookWorker(ctx: *ChildHookCtx) void {
    defer {
        if (has_posix_vm) {
            if (ctx.stdin_fd > 2) _ = host_c.close(ctx.stdin_fd);
            if (ctx.stdout_fd > 2) _ = host_c.close(ctx.stdout_fd);
            if (ctx.stderr_fd > 2) _ = host_c.close(ctx.stderr_fd);
        }
        freeChildHookCtx(ctx);
    }

    const rc: i32 = if (ctx.hook_fn) |fn_ptr|
        fn_ptr(
            ctx.cwd,
            ctx.prog,
            ctx.argv,
            ctx.envp,
            ctx.stdin_fd,
            ctx.stdout_fd,
            ctx.stderr_fd,
            &ctx.child_state.cancel_flag,
        )
    else
        127;

    ctx.child_state.finishFromWorker(rc);
}

fn readGuestStringArray(proc: *vm_mod.GuestProcess, ptr_array_addr: u64) ![][]const u8 {
    const alloc = std.heap.c_allocator;
    var list = std.ArrayListUnmanaged([]const u8).empty;
    errdefer {
        for (list.items) |s| alloc.free(s);
        list.deinit(alloc);
    }
    if (ptr_array_addr == 0) return list.toOwnedSlice(alloc);

    var str_buf: [8192]u8 = undefined;
    var idx: usize = 0;
    while (idx < 256) : (idx += 1) {
        const str_ptr = proc.memReadU64(ptr_array_addr +% idx * 8) orelse return error.Fault;
        if (str_ptr == 0) break;
        const s = proc.memReadCString(str_ptr, &str_buf) orelse return error.Fault;
        const duped = try alloc.dupe(u8, s);
        try list.append(alloc, duped);
    }
    return list.toOwnedSlice(alloc);
}

// ============================================================================
// Main Syscall Dispatcher (`aarch64-linux`)
// ============================================================================

pub fn fillRandomBytes(dst: []u8) void {
    if (dst.len == 0) return;
    if (comptime is_darwin) {
        host_c.arc4random_buf(dst.ptr, dst.len);
        return;
    }
    if (std.c.fopen("/dev/urandom", "rb")) |fp| {
        defer _ = std.c.fclose(fp);
        var done: usize = 0;
        while (done < dst.len) {
            const n = std.c.fread(dst.ptr + done, 1, dst.len - done, fp);
            if (n == 0) break;
            done += n;
        }
        if (done == dst.len) return;
    }
    var state: u64 = @truncate(profiler.nowNs() ^ 0x9E37_79B9_7F4A_7C15);
    for (dst) |*b| {
        state = state *% 6364136223846793005 +% 1442695040888963407;
        b.* = @truncate(state >> 24);
    }
}

pub fn handleSyscall(proc: *vm_mod.GuestProcess, thr: *vm_mod.GuestThread) void {
    thr.stat_syscalls +%= 1;
    const sysno = thr.x[8];
    const a0 = thr.x[0];
    const a1 = thr.x[1];
    const a2 = thr.x[2];
    const a3 = thr.x[3];
    const a4 = thr.x[4];
    const a5 = thr.x[5];

    if (comptime !has_posix_vm) {
        thr.x[0] = @bitCast(-LinuxErr.ENOSYS);
        return;
    }

    const res: i64 = dispatchSyscall(proc, thr, sysno, a0, a1, a2, a3, a4, a5);
    thr.x[0] = @bitCast(res);
}

fn finishVforkExitWithoutExec(proc: *vm_mod.GuestProcess, vf: *VforkState, code: i32) void {
    const cpid = allocGlobalSyntheticPid();
    if (proc.children.registerChild(cpid, proc.pgid)) |child| {
        proc.children.markDone(child, code);
    } else {
        releaseGlobalSyntheticPid(cpid);
    }
    _ = host_c.pthread_mutex_lock(&vf.mutex);
    vf.result_pid = @intCast(cpid);
    vf.completed.store(true, .release);
    _ = host_c.pthread_cond_broadcast(&vf.cond);
    _ = host_c.pthread_mutex_unlock(&vf.mutex);
}

fn dispatchSyscall(
    proc: *vm_mod.GuestProcess,
    thr: *vm_mod.GuestThread,
    sysno: u64,
    a0: u64,
    a1: u64,
    a2: u64,
    a3: u64,
    a4: u64,
    a5: u64,
) i64 {
    const fdt = activeFdTable(proc, thr);

    switch (sysno) {
        SYS.exit => {
            const code: i32 = @truncate(@as(i64, @bitCast(a0)));
            if (thr.vfork_state) |vf| {
                finishVforkExitWithoutExec(proc, vf, code);
                thr.halted = true;
                thr.exit_code = code;
                return 0;
            }
            if (thr.clear_child_tid != 0) {
                _ = proc.memAtomicStoreU32(thr.clear_child_tid, 0);
                _ = proc.futex.wake(thr.clear_child_tid, 1, 0xFFFF_FFFF);
            }
            thr.halted = true;
            thr.exit_code = code;
            return 0;
        },
        SYS.exit_group => {
            const code: i32 = @truncate(@as(i64, @bitCast(a0)));
            if (thr.vfork_state) |vf| {
                finishVforkExitWithoutExec(proc, vf, code);
                thr.halted = true;
                thr.exit_code = code;
                return 0;
            }
            proc.requestExit(code);
            thr.halted = true;
            thr.exit_code = code;
            return 0;
        },
        SYS.set_tid_address => {
            thr.clear_child_tid = a0;
            return @intCast(thr.tid);
        },
        SYS.set_robust_list => return 0,
        SYS.get_robust_list => return -LinuxErr.EPERM,
        SYS.rseq => return -LinuxErr.ENOSYS,
        SYS.membarrier => return 0,

        SYS.getpid => return @intCast(proc.pid),
        SYS.getppid => return @intCast(proc.ppid),
        SYS.gettid => return @intCast(thr.tid),
        SYS.getuid, SYS.geteuid, SYS.getgid, SYS.getegid => return 1000,
        SYS.getresuid, SYS.getresgid => {
            if (a0 != 0) _ = proc.memWriteU32(a0, 1000);
            if (a1 != 0) _ = proc.memWriteU32(a1, 1000);
            if (a2 != 0) _ = proc.memWriteU32(a2, 1000);
            return 0;
        },
        SYS.setuid, SYS.setgid, SYS.setreuid, SYS.setregid, SYS.setresuid, SYS.setresgid, SYS.setgroups => return 0,
        SYS.getgroups => {
            const sz: i32 = @truncate(@as(i64, @bitCast(a0)));
            if (sz > 0 and a1 != 0) _ = proc.memWriteU32(a1, 1000);
            return 1;
        },
        SYS.getpgid => {
            const tpid: u32 = @truncate(a0);
            if (tpid == 0 or tpid == proc.pid) return @intCast(proc.pgid);
            if (getSyntheticPidMeta(proc, tpid)) |m| return @intCast(m.pgid);
            return -LinuxErr.ESRCH;
        },
        SYS.getsid => return @intCast(proc.pgid),
        SYS.setpgid => {
            const tpid: u32 = @truncate(a0);
            const tpgid: u32 = @truncate(a1);
            if (thr.vfork_state) |vf| {
                if (tpid == 0 or tpid == proc.pid) {
                    vf.set_own_pgid = (tpgid == 0);
                    vf.explicit_pgid = tpgid;
                }
                return 0;
            }
            if (tpid == 0 or tpid == proc.pid) {
                proc.pgid = if (tpgid == 0) proc.pid else tpgid;
                updateSyntheticPidMeta(proc.pid, proc.ppid, proc.pgid, proc.exeSlice());
                return 0;
            }
            _ = proc.children.setChildPgid(tpid, if (tpgid == 0) tpid else tpgid, proc.pgid);
            return 0;
        },
        SYS.setsid => {
            if (thr.vfork_state) |vf| {
                vf.setsid_called = true;
                vf.set_own_pgid = true;
                return @intCast(proc.pid);
            }
            proc.pgid = proc.pid;
            updateSyntheticPidMeta(proc.pid, proc.ppid, proc.pgid, proc.exeSlice());
            return @intCast(proc.pgid);
        },
        SYS.umask => return 0o022,
        SYS.capget => return 0,
        SYS.capset => return 0,

        SYS.uname => {
            var uts: [390]u8 = @splat(0);
            const fields = [_][]const u8{
                "Linux",
                "lightning-ios",
                "6.6.0-lightning",
                "#1 SMP",
                "aarch64",
                "(none)",
            };
            for (fields, 0..) |f, idx| {
                const off = idx * 65;
                @memcpy(uts[off .. off + f.len], f);
            }
            if (!proc.memWriteBytes(a0, &uts)) return -LinuxErr.EFAULT;
            return 0;
        },
        SYS.sysinfo => {
            const si = LinuxSysinfo{};
            if (!proc.memWriteBytes(a0, std.mem.asBytes(&si))) return -LinuxErr.EFAULT;
            return 0;
        },
        SYS.getcpu => {
            if (a0 != 0) _ = proc.memWriteU32(a0, 0);
            if (a1 != 0) _ = proc.memWriteU32(a1, 0);
            return 0;
        },
        SYS.sched_yield => {
            std.Thread.yield() catch {};
            return 0;
        },
        SYS.sched_getaffinity => {
            const cpusetsize: usize = @intCast(@min(a1, 128));
            if (cpusetsize == 0) return -LinuxErr.EINVAL;
            var mask: [128]u8 = @splat(0);
            mask[0] = 0x0F; // Report 4 virtual cores
            const write_n = @min(cpusetsize, @as(usize, 8));
            if (!proc.memWriteBytes(a2, mask[0..write_n])) return -LinuxErr.EFAULT;
            return @intCast(write_n);
        },
        SYS.sched_setaffinity,
        SYS.sched_setparam,
        SYS.sched_setscheduler,
        SYS.sched_getscheduler,
        SYS.sched_get_priority_max,
        SYS.sched_get_priority_min,
        SYS.setpriority,
        SYS.getpriority,
        SYS.ioprio_set,
        => return 0,
        SYS.sched_getparam => {
            if (a1 != 0) {
                if (!proc.memWriteU32(a1, 0)) return -LinuxErr.EFAULT;
            }
            return 0;
        },
        SYS.ptrace => return -LinuxErr.EPERM,
        SYS.chroot => return -LinuxErr.EPERM,
        SYS.getitimer, SYS.setitimer, SYS.timer_create, SYS.timer_settime, SYS.timer_delete => return -LinuxErr.ENOSYS,
        SYS.landlock_create_ruleset, SYS.landlock_add_rule, SYS.landlock_restrict_self, SYS.process_vm_readv => return -LinuxErr.ENOSYS,
        SYS.prctl => {
            if (a0 == 16 and a1 != 0) { // PR_GET_NAME
                const nm = "lightning-cli\x00";
                _ = proc.memWriteBytes(a1, nm);
            }
            return 0;
        },
        SYS.getrlimit => {
            const res_id: u32 = @truncate(a0);
            if (a1 != 0) {
                var rlim: [2]u64 = .{ 0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF };
                if (res_id == 7) {
                    rlim = .{ MaxGuestFds, MaxGuestFds };
                } else if (res_id == 3) {
                    rlim = .{ vm_mod.GuestMainStackSize, 64 * 1024 * 1024 };
                }
                if (!proc.memWriteBytes(a1, std.mem.asBytes(&rlim))) return -LinuxErr.EFAULT;
            }
            return 0;
        },
        SYS.prlimit64 => {
            const res_id: u32 = @truncate(a1);
            if (a3 != 0) {
                var rlim: [2]u64 = .{ 0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF };
                if (res_id == 7) { // RLIMIT_NOFILE
                    rlim = .{ MaxGuestFds, MaxGuestFds };
                } else if (res_id == 3) { // RLIMIT_STACK
                    rlim = .{ vm_mod.GuestMainStackSize, 64 * 1024 * 1024 };
                }
                if (!proc.memWriteBytes(a3, std.mem.asBytes(&rlim))) return -LinuxErr.EFAULT;
            }
            return 0;
        },
        SYS.getrusage => {
            var ru: [144]u8 = @splat(0);
            if (a1 != 0 and !proc.memWriteBytes(a1, &ru)) return -LinuxErr.EFAULT;
            return 0;
        },

        SYS.getrandom => {
            const buflen: usize = @intCast(@min(a1, 4096));
            if (buflen == 0) return 0;
            var tmp: [4096]u8 = undefined;
            fillRandomBytes(tmp[0..buflen]);
            if (!proc.memWriteBytes(a0, tmp[0..buflen])) return -LinuxErr.EFAULT;
            return @intCast(buflen);
        },

        SYS.clock_gettime => {
            const clk: c_int = @intCast(@as(i32, @truncate(@as(i64, @bitCast(a0)))));
            var lts: LinuxTimespec = .{};
            if (clk == 0 or clk == 5) { // CLOCK_REALTIME / REALTIME_COARSE
                var hts: std.c.timespec = undefined;
                if (host_c.clock_gettime(0, &hts) == 0) {
                    lts.tv_sec = @intCast(hts.sec);
                    lts.tv_nsec = @intCast(hts.nsec);
                }
            } else {
                const ns = profiler.nowNs();
                lts.tv_sec = @intCast(ns / 1_000_000_000);
                lts.tv_nsec = @intCast(ns % 1_000_000_000);
            }
            if (!proc.memWriteBytes(a1, std.mem.asBytes(&lts))) return -LinuxErr.EFAULT;
            return 0;
        },
        SYS.clock_getres => {
            if (a1 != 0) {
                const res_ts = LinuxTimespec{ .tv_sec = 0, .tv_nsec = 1 };
                if (!proc.memWriteBytes(a1, std.mem.asBytes(&res_ts))) return -LinuxErr.EFAULT;
            }
            return 0;
        },
        SYS.gettimeofday => {
            if (a0 != 0) {
                var hts: std.c.timespec = undefined;
                _ = host_c.clock_gettime(0, &hts);
                const tv = [2]i64{ @intCast(hts.sec), @intCast(@divTrunc(hts.nsec, 1000)) };
                if (!proc.memWriteBytes(a0, std.mem.asBytes(&tv))) return -LinuxErr.EFAULT;
            }
            return 0;
        },
        SYS.nanosleep => {
            var req: LinuxTimespec = undefined;
            if (!proc.memReadBytes(a0, std.mem.asBytes(&req))) return -LinuxErr.EFAULT;
            if (req.tv_sec < 0 or req.tv_nsec < 0 or req.tv_nsec >= 1_000_000_000) return -LinuxErr.EINVAL;
            const req_ns: i128 = @as(i128, req.tv_sec) * 1_000_000_000 + @as(i128, req.tv_nsec);
            var rem_ns: i64 = @intCast(std.math.clamp(req_ns, 0, std.math.maxInt(i64)));
            while (rem_ns > 0) {
                if (proc.cancelRequested()) return -LinuxErr.EINTR;
                const slice_ns = @min(rem_ns, 50_000_000);
                const hts = std.c.timespec{
                    .sec = @intCast(@divTrunc(slice_ns, 1_000_000_000)),
                    .nsec = @intCast(@mod(slice_ns, 1_000_000_000)),
                };
                _ = host_c.nanosleep(&hts, null);
                rem_ns -= slice_ns;
            }
            if (a1 != 0) {
                const z = LinuxTimespec{};
                _ = proc.memWriteBytes(a1, std.mem.asBytes(&z));
            }
            return 0;
        },
        SYS.clock_nanosleep => {
            var req: LinuxTimespec = undefined;
            if (!proc.memReadBytes(a2, std.mem.asBytes(&req))) return -LinuxErr.EFAULT;
            const flags: u32 = @truncate(a1);
            if (req.tv_nsec < 0 or req.tv_nsec >= 1_000_000_000) return -LinuxErr.EINVAL;
            if (flags != 1 and req.tv_sec < 0) return -LinuxErr.EINVAL;
            var req_ns: i128 = @as(i128, req.tv_sec) * 1_000_000_000 + @as(i128, req.tv_nsec);
            if (flags == 1) { // TIMER_ABSTIME
                req_ns -= @as(i128, @intCast(profiler.nowNs()));
            }
            var rem_ns: i64 = @intCast(std.math.clamp(req_ns, 0, std.math.maxInt(i64)));
            while (rem_ns > 0) {
                if (proc.cancelRequested()) return -LinuxErr.EINTR;
                const slice_ns = @min(rem_ns, 50_000_000);
                const hts = std.c.timespec{
                    .sec = @intCast(@divTrunc(slice_ns, 1_000_000_000)),
                    .nsec = @intCast(@mod(slice_ns, 1_000_000_000)),
                };
                _ = host_c.nanosleep(&hts, null);
                rem_ns -= slice_ns;
            }
            return 0;
        },

        SYS.rt_sigaction => {
            const sig: usize = @truncate(a0);
            if (sig == 0 or sig > 64 or sig == 9 or sig == 19) return -LinuxErr.EINVAL;
            if (thr.vfork_state) |vf| {
                if (a2 != 0) {
                    if (!proc.memWriteBytes(a2, &vf.sigactions[sig - 1])) return -LinuxErr.EFAULT;
                }
                if (a1 != 0) {
                    var new_act: [32]u8 = undefined;
                    if (!proc.memReadBytes(a1, &new_act)) return -LinuxErr.EFAULT;
                    vf.sigactions[sig - 1] = new_act;
                }
                return 0;
            }
            proc.sig_lock.lock();
            defer proc.sig_lock.unlock();
            if (a2 != 0) {
                if (!proc.memWriteBytes(a2, &proc.sigactions[sig - 1])) return -LinuxErr.EFAULT;
            }
            if (a1 != 0) {
                var new_act: [32]u8 = undefined;
                if (!proc.memReadBytes(a1, &new_act)) return -LinuxErr.EFAULT;
                proc.sigactions[sig - 1] = new_act;
            }
            return 0;
        },
        SYS.rt_sigprocmask => {
            const how: u32 = @truncate(a0);
            if (a2 != 0) {
                _ = proc.memWriteU64(a2, thr.sigmask);
            }
            if (a1 != 0) {
                const new_mask = proc.memReadU64(a1) orelse return -LinuxErr.EFAULT;
                switch (how) {
                    0 => thr.sigmask |= new_mask, // SIG_BLOCK
                    1 => thr.sigmask &= ~new_mask, // SIG_UNBLOCK
                    2 => thr.sigmask = new_mask, // SIG_SETMASK
                    else => return -LinuxErr.EINVAL,
                }
            }
            return 0;
        },
        SYS.rt_sigpending => {
            if (a0 != 0) _ = proc.memWriteU64(a0, 0);
            return 0;
        },
        SYS.sigaltstack => {
            if (a1 != 0) {
                if (!proc.memWriteBytes(a1, &thr.altstack)) return -LinuxErr.EFAULT;
            }
            if (a0 != 0) {
                var new_ss: [24]u8 = undefined;
                if (!proc.memReadBytes(a0, &new_ss)) return -LinuxErr.EFAULT;
                const ss_flags = std.mem.readInt(i32, new_ss[8..12], .little);
                const ss_size = std.mem.readInt(u64, new_ss[16..24], .little);
                if ((ss_flags & 2) != 0) { // SS_DISABLE
                    thr.altstack = @splat(0);
                    std.mem.writeInt(i32, thr.altstack[8..12], 2, .little);
                } else {
                    if (ss_size < 2048) return -LinuxErr.ENOMEM;
                    thr.altstack = new_ss;
                    std.mem.writeInt(i32, thr.altstack[8..12], ss_flags & ~@as(i32, 1), .little);
                }
            }
            return 0;
        },
        SYS.rt_sigtimedwait => {
            if (a2 != 0) {
                var ts: LinuxTimespec = undefined;
                if (!proc.memReadBytes(a2, std.mem.asBytes(&ts))) return -LinuxErr.EFAULT;
                if (ts.tv_sec > 0 or ts.tv_nsec > 0) {
                    if (proc.cancelRequested()) return -LinuxErr.EINTR;
                    const req_ns: i128 = @as(i128, ts.tv_sec) * 1_000_000_000 + @as(i128, ts.tv_nsec);
                    const ns: i64 = @intCast(std.math.clamp(req_ns, 0, 20_000_000));
                    if (ns > 0) {
                        const hts = std.c.timespec{ .sec = 0, .nsec = @intCast(ns) };
                        _ = host_c.nanosleep(&hts, null);
                    }
                    if (proc.cancelRequested()) return -LinuxErr.EINTR;
                }
            }
            return -LinuxErr.EAGAIN;
        },
        SYS.rt_sigsuspend => {
            const hts = std.c.timespec{ .sec = 0, .nsec = 10_000_000 };
            _ = host_c.nanosleep(&hts, null);
            return -LinuxErr.EINTR;
        },
        SYS.tkill, SYS.tgkill => return 0,
        SYS.kill => {
            const tpid: i32 = @truncate(@as(i64, @bitCast(a0)));
            const sig: i32 = @truncate(@as(i64, @bitCast(a1)));
            var matched = false;
            if (tpid == @as(i32, @intCast(proc.pid)) or tpid == 0 or tpid == -1) {
                matched = true;
            } else if (tpid < -1) {
                const target_pgid: u32 = @truncate(@as(u64, @intCast(-@as(i64, tpid))));
                if (target_pgid == proc.pgid or target_pgid == proc.pid) matched = true;
            } else if (tpid > 0 and isSyntheticPidAlive(@intCast(tpid))) {
                matched = true;
            }
            if (proc.children.signalTargets(proc, tpid, sig)) {
                matched = true;
            }
            if (matched) return 0;
            return -LinuxErr.ESRCH;
        },

        SYS.brk => return @bitCast(proc.guestBrk(a0)),
        SYS.mmap => {
            const addr = a0;
            const len = a1;
            const prot: u32 = @truncate(a2);
            const flags: u32 = @truncate(a3);
            const fd: i32 = @truncate(@as(i64, @bitCast(a4)));
            const offset: i64 = @bitCast(a5);
            var host_fd: c_int = -1;
            if ((flags & 0x20) == 0 and fd >= 0) { // not MAP_ANONYMOUS
                const slot = fdt.getSlotCopy(fd) orelse return -LinuxErr.EBADF;
                if (slot.kind == .host_file_or_pipe) host_fd = slot.host_fd;
            }
            return proc.guestMmap(addr, len, prot, flags, host_fd, offset);
        },
        SYS.munmap => return proc.guestMunmap(a0, a1),
        SYS.mprotect => return proc.guestMprotect(a0, a1, @truncate(a2)),
        SYS.mremap => return proc.guestMremap(a0, a1, a2, @truncate(a3), a4),
        SYS.madvise => return proc.guestMadvise(a0, a1, @truncate(@as(i64, @bitCast(a2)))),
        SYS.msync, SYS.mlock, SYS.munlock, SYS.mlockall, SYS.munlockall => return 0,
        SYS.mincore => {
            if (a1 == 0) return 0;
            const pages: usize = @min(@as(usize, @intCast((a1 +| 4095) >> 12)), 65536);
            var ones: [256]u8 = @splat(1);
            var pos: usize = 0;
            while (pos < pages) {
                const c = @min(ones.len, pages - pos);
                if (!proc.memWriteBytes(a2 +% pos, ones[0..c])) return -LinuxErr.EFAULT;
                pos += c;
            }
            return 0;
        },

        SYS.getcwd => {
            const buflen: usize = @intCast(a1);
            const cwd = activeCwd(proc, thr);
            if (cwd.len + 1 > buflen) return -LinuxErr.ERANGE;
            if (!proc.memWriteBytes(a0, cwd)) return -LinuxErr.EFAULT;
            if (!proc.memWriteBytes(a0 +% cwd.len, &.{0})) return -LinuxErr.EFAULT;
            return @intCast(cwd.len + 1);
        },
        SYS.chdir => {
            var pbuf: [1024]u8 = undefined;
            const raw = proc.memReadCString(a0, &pbuf) orelse return -LinuxErr.EFAULT;
            var clean_buf: [1024]u8 = undefined;
            var host_buf: [1024]u8 = undefined;
            const target = resolveVfsTarget(proc, thr, -100, raw, &host_buf, &clean_buf) orelse return -LinuxErr.ENOENT;
            switch (target) {
                .host => |hz| {
                    if (!fs_util.isDirectoryOnDisk(hz.ptr)) return -LinuxErr.ENOENT;
                    if (thr.vfork_state) |vf| {
                        const n = @min(hz.len, vf.cwd_buf.len);
                        @memcpy(vf.cwd_buf[0..n], hz[0..n]);
                        vf.cwd_len = n;
                    } else {
                        proc.setCwd(hz);
                    }
                    return 0;
                },
                else => return -LinuxErr.ENOTDIR,
            }
        },
        SYS.fchdir => {
            const fd: i32 = @truncate(@as(i64, @bitCast(a0)));
            var dir_path_buf: [512]u8 = undefined;
            const sp = fdt.getFdPath(fd, &dir_path_buf) orelse return -LinuxErr.EBADF;
            if (sp.len == 0) return -LinuxErr.ENOTDIR;
            if (thr.vfork_state) |vf| {
                const n = @min(sp.len, vf.cwd_buf.len);
                @memcpy(vf.cwd_buf[0..n], sp[0..n]);
                vf.cwd_len = n;
            } else {
                proc.setCwd(sp);
            }
            return 0;
        },

        SYS.openat => return sysOpenAt(proc, thr, @truncate(@as(i64, @bitCast(a0))), a1, @truncate(a2), @truncate(a3)),
        SYS.openat2 => {
            var how_buf: [24]u8 = undefined;
            if (!proc.memReadBytes(a2, &how_buf)) return -LinuxErr.EFAULT;
            const lflags: u32 = @truncate(std.mem.readInt(u64, how_buf[0..8], .little));
            const mode: u32 = @truncate(std.mem.readInt(u64, how_buf[8..16], .little));
            return sysOpenAt(proc, thr, @truncate(@as(i64, @bitCast(a0))), a1, lflags, mode);
        },
        SYS.close => {
            const fd: i32 = @truncate(@as(i64, @bitCast(a0)));
            if (fd < 0 or fd >= @as(i32, @intCast(MaxGuestFds))) return -LinuxErr.EBADF;
            fdt.lock.lock();
            defer fdt.lock.unlock();
            if (fdt.slots[@intCast(fd)].kind == .empty) return -LinuxErr.EBADF;
            fdt.closeSlotLocked(@intCast(fd));
            return 0;
        },
        SYS.close_range => {
            const first_u: u32 = @truncate(a0);
            const last_u: u32 = @truncate(a1);
            const flags_u: u32 = @truncate(a2);
            if (first_u > last_u or (flags_u & ~@as(u32, 0x6)) != 0) return -LinuxErr.EINVAL;
            if (first_u >= MaxGuestFds) return 0;
            const first: usize = @intCast(first_u);
            const last: usize = @intCast(@min(@as(usize, last_u), MaxGuestFds - 1));
            const cloexec_only = (flags_u & 0x4) != 0; // CLOSE_RANGE_CLOEXEC
            fdt.lock.lock();
            defer fdt.lock.unlock();
            var idx = first;
            while (idx <= last) : (idx += 1) {
                if (cloexec_only) {
                    if (fdt.slots[idx].kind != .empty) fdt.slots[idx].cloexec = true;
                } else {
                    fdt.closeSlotLocked(idx);
                }
            }
            return 0;
        },
        SYS.dup => return sysDupRange(fdt, @truncate(@as(i64, @bitCast(a0))), 0, false),
        SYS.dup3 => return sysDup3(fdt, @truncate(@as(i64, @bitCast(a0))), @truncate(@as(i64, @bitCast(a1))), @truncate(a2)),
        SYS.pipe2 => return sysPipe2(proc, fdt, a0, @truncate(a1)),
        SYS.eventfd2 => return sysEventFd2(fdt, @truncate(a0), @truncate(a1)),
        SYS.fcntl => return sysFcntl(proc, fdt, @truncate(@as(i64, @bitCast(a0))), @truncate(@as(i64, @bitCast(a1))), a2),
        SYS.flock => return sysFlock(proc, fdt, @truncate(@as(i64, @bitCast(a0))), @truncate(@as(i64, @bitCast(a1)))),
        SYS.ioctl => return sysIoctl(proc, thr, fdt, @truncate(@as(i64, @bitCast(a0))), a1, a2),

        SYS.read => return sysRead(proc, thr, fdt, @truncate(@as(i64, @bitCast(a0))), a1, @intCast(a2), null),
        SYS.write => return sysWrite(proc, thr, fdt, @truncate(@as(i64, @bitCast(a0))), a1, @intCast(a2), null),
        SYS.pread64 => return sysRead(proc, thr, fdt, @truncate(@as(i64, @bitCast(a0))), a1, @intCast(a2), @as(i64, @bitCast(a3))),
        SYS.pwrite64 => return sysWrite(proc, thr, fdt, @truncate(@as(i64, @bitCast(a0))), a1, @intCast(a2), @as(i64, @bitCast(a3))),
        SYS.readv, SYS.preadv, SYS.preadv2 => {
            const off_opt: ?i64 = if (sysno == SYS.readv) null else @bitCast(a3);
            return sysReadv(proc, thr, fdt, @truncate(@as(i64, @bitCast(a0))), a1, @truncate(a2), off_opt);
        },
        SYS.writev, SYS.pwritev, SYS.pwritev2 => {
            const off_opt: ?i64 = if (sysno == SYS.writev) null else @bitCast(a3);
            return sysWritev(proc, thr, fdt, @truncate(@as(i64, @bitCast(a0))), a1, @truncate(a2), off_opt);
        },
        SYS.lseek => {
            const fd: i32 = @truncate(@as(i64, @bitCast(a0)));
            const off: i64 = @bitCast(a1);
            const whence: c_int = @truncate(@as(i64, @bitCast(a2)));
            fdt.lock.lock();
            defer fdt.lock.unlock();
            if (fd < 0 or fd >= @as(i32, @intCast(MaxGuestFds))) return -LinuxErr.EBADF;
            const slot = &fdt.slots[@intCast(fd)];
            switch (slot.kind) {
                .empty => return -LinuxErr.EBADF,
                .host_file_or_pipe => {
                    const r = host_c.lseek(slot.host_fd, off, whence);
                    return if (r < 0) currentNegErrno() else r;
                },
                .synthetic_mem => {
                    const mlen: i64 = @intCast(if (slot.mem_bytes) |mb| mb.len else 0);
                    const new_pos: i64 = switch (whence) {
                        0 => off,
                        1 => std.math.add(i64, @intCast(slot.mem_pos), off) catch return -LinuxErr.EINVAL,
                        2 => std.math.add(i64, mlen, off) catch return -LinuxErr.EINVAL,
                        else => return -LinuxErr.EINVAL,
                    };
                    if (new_pos < 0) return -LinuxErr.EINVAL;
                    slot.mem_pos = @intCast(@min(new_pos, mlen));
                    return @intCast(slot.mem_pos);
                },
                .dev_null, .dev_zero, .dev_urandom => return 0,
                else => return -LinuxErr.ESPIPE,
            }
        },
        SYS.fsync => {
            const slot = fdt.getSlotCopy(@truncate(@as(i64, @bitCast(a0)))) orelse return -LinuxErr.EBADF;
            if (slot.kind == .host_file_or_pipe) {
                return if (host_c.fsync(slot.host_fd) != 0) currentNegErrno() else 0;
            }
            return 0;
        },
        SYS.fdatasync => {
            const slot = fdt.getSlotCopy(@truncate(@as(i64, @bitCast(a0)))) orelse return -LinuxErr.EBADF;
            if (slot.kind == .host_file_or_pipe) {
                if (comptime is_darwin) {
                    return if (host_c.fsync(slot.host_fd) != 0) currentNegErrno() else 0;
                } else {
                    return if (host_c.fdatasync(slot.host_fd) != 0) currentNegErrno() else 0;
                }
            }
            return 0;
        },
        SYS.sync, SYS.fadvise64 => return 0,
        SYS.ftruncate => {
            const slot = fdt.getSlotCopy(@truncate(@as(i64, @bitCast(a0)))) orelse return -LinuxErr.EBADF;
            if (slot.kind != .host_file_or_pipe) return -LinuxErr.EINVAL;
            return if (host_c.ftruncate(slot.host_fd, @bitCast(a1)) != 0) currentNegErrno() else 0;
        },
        SYS.truncate => {
            var pbuf: [1024]u8 = undefined;
            const raw = proc.memReadCString(a0, &pbuf) orelse return -LinuxErr.EFAULT;
            var clean_buf: [1024]u8 = undefined;
            var host_buf: [1024]u8 = undefined;
            const target = resolveVfsTarget(proc, thr, -100, raw, &host_buf, &clean_buf) orelse return -LinuxErr.ENOENT;
            switch (target) {
                .host => |hz| {
                    const hfd = host_c.open(hz.ptr, 1); // O_WRONLY
                    if (hfd < 0) return currentNegErrno();
                    defer _ = host_c.close(hfd);
                    return if (host_c.ftruncate(hfd, @bitCast(a1)) != 0) currentNegErrno() else 0;
                },
                else => return -LinuxErr.EINVAL,
            }
        },
        SYS.fallocate => return 0,

        SYS.newfstatat => return sysNewfstatat(proc, thr, @truncate(@as(i64, @bitCast(a0))), a1, a2, @truncate(a3)),
        SYS.fstat => return sysFstat(proc, fdt, @truncate(@as(i64, @bitCast(a0))), a1),
        SYS.statx => return sysStatx(proc, thr, @truncate(@as(i64, @bitCast(a0))), a1, @truncate(a2), a4),
        SYS.faccessat, SYS.faccessat2 => return sysFaccessat(proc, thr, @truncate(@as(i64, @bitCast(a0))), a1),
        SYS.readlinkat => return sysReadlinkat(proc, thr, @truncate(@as(i64, @bitCast(a0))), a1, a2, @intCast(a3)),
        SYS.getdents64 => return sysGetdents64(proc, fdt, @truncate(@as(i64, @bitCast(a0))), a1, @intCast(a2)),
        SYS.mkdirat => {
            const dirfd: i32 = @truncate(@as(i64, @bitCast(a0)));
            var pbuf: [1024]u8 = undefined;
            const raw = proc.memReadCString(a1, &pbuf) orelse return -LinuxErr.EFAULT;
            var clean_buf: [1024]u8 = undefined;
            var host_buf: [1024]u8 = undefined;
            const target = resolveVfsTarget(proc, thr, dirfd, raw, &host_buf, &clean_buf) orelse return -LinuxErr.ENOENT;
            return switch (target) {
                .host => |hz| if (host_c.mkdir(hz.ptr, @truncate(a2)) != 0) currentNegErrno() else 0,
                else => -LinuxErr.EACCES,
            };
        },
        SYS.unlinkat => {
            const dirfd: i32 = @truncate(@as(i64, @bitCast(a0)));
            const flags: u32 = @truncate(a2);
            var pbuf: [1024]u8 = undefined;
            const raw = proc.memReadCString(a1, &pbuf) orelse return -LinuxErr.EFAULT;
            var clean_buf: [1024]u8 = undefined;
            var host_buf: [1024]u8 = undefined;
            const target = resolveVfsTarget(proc, thr, dirfd, raw, &host_buf, &clean_buf) orelse return -LinuxErr.ENOENT;
            return switch (target) {
                .host => |hz| if ((flags & 0x200) != 0)
                    (if (host_c.rmdir(hz.ptr) != 0) currentNegErrno() else 0)
                else
                    (if (host_c.unlink(hz.ptr) != 0) currentNegErrno() else 0),
                else => -LinuxErr.EACCES,
            };
        },
        SYS.renameat, SYS.renameat2 => {
            var old_buf: [1024]u8 = undefined;
            var new_buf: [1024]u8 = undefined;
            const old_raw = proc.memReadCString(a1, &old_buf) orelse return -LinuxErr.EFAULT;
            const new_raw = proc.memReadCString(a3, &new_buf) orelse return -LinuxErr.EFAULT;
            var oc: [1024]u8 = undefined;
            var nc: [1024]u8 = undefined;
            var oh: [1024]u8 = undefined;
            var nh: [1024]u8 = undefined;
            const ot = resolveVfsTarget(proc, thr, @truncate(@as(i64, @bitCast(a0))), old_raw, &oh, &oc) orelse return -LinuxErr.ENOENT;
            const nt = resolveVfsTarget(proc, thr, @truncate(@as(i64, @bitCast(a2))), new_raw, &nh, &nc) orelse return -LinuxErr.ENOENT;
            if (ot == .host and nt == .host) {
                return if (host_c.rename(ot.host.ptr, nt.host.ptr) != 0) currentNegErrno() else 0;
            }
            return -LinuxErr.EACCES;
        },
        SYS.symlinkat => {
            var tbuf: [1024]u8 = undefined;
            var lbuf: [1024]u8 = undefined;
            const targ = proc.memReadCString(a0, &tbuf) orelse return -LinuxErr.EFAULT;
            const link_raw = proc.memReadCString(a2, &lbuf) orelse return -LinuxErr.EFAULT;
            var lc: [1024]u8 = undefined;
            var lh: [1024]u8 = undefined;
            const lt = resolveVfsTarget(proc, thr, @truncate(@as(i64, @bitCast(a1))), link_raw, &lh, &lc) orelse return -LinuxErr.ENOENT;
            if (lt == .host) {
                var targ_z: [1024:0]u8 = @splat(0);
                @memcpy(targ_z[0..targ.len], targ);
                return if (host_c.symlink(&targ_z, lt.host.ptr) != 0) currentNegErrno() else 0;
            }
            return -LinuxErr.EACCES;
        },
        SYS.linkat => {
            var obuf: [1024]u8 = undefined;
            var nbuf: [1024]u8 = undefined;
            const old_raw = proc.memReadCString(a1, &obuf) orelse return -LinuxErr.EFAULT;
            const new_raw = proc.memReadCString(a3, &nbuf) orelse return -LinuxErr.EFAULT;
            var oc: [1024]u8 = undefined;
            var nc: [1024]u8 = undefined;
            var oh: [1024]u8 = undefined;
            var nh: [1024]u8 = undefined;
            const ot = resolveVfsTarget(proc, thr, @truncate(@as(i64, @bitCast(a0))), old_raw, &oh, &oc) orelse return -LinuxErr.ENOENT;
            const nt = resolveVfsTarget(proc, thr, @truncate(@as(i64, @bitCast(a2))), new_raw, &nh, &nc) orelse return -LinuxErr.ENOENT;
            if (nt != .host) return -LinuxErr.EACCES;
            var src_buf: [1024]u8 = undefined;
            const src_z: [:0]const u8 = switch (ot) {
                .host => |hz| hz,
                .proc_self_exe => bundle.bufPrintZ(&src_buf, "{s}", .{proc.exeSlice()}) catch return -LinuxErr.ENOENT,
                else => return -LinuxErr.EACCES,
            };
            if (host_c.link(src_z.ptr, nt.host.ptr) == 0) return 0;
            const herr = std.c._errno().*;
            if (herr == 1 or herr == 13 or herr == 18) { // EPERM/EACCES/EXDEV -> fallback symlink
                if (host_c.symlink(src_z.ptr, nt.host.ptr) == 0) return 0;
            }
            return currentNegErrno();
        },
        SYS.fchmod => {
            const slot = fdt.getSlotCopy(@truncate(@as(i64, @bitCast(a0)))) orelse return -LinuxErr.EBADF;
            if (!slot.is_tty and slot.kind == .host_file_or_pipe) _ = host_c.fchmod(slot.host_fd, @truncate(a1));
            return 0;
        },
        SYS.fchmodat, SYS.fchmodat2 => {
            var pbuf: [1024]u8 = undefined;
            const raw = proc.memReadCString(a1, &pbuf) orelse return -LinuxErr.EFAULT;
            var cbuf: [1024]u8 = undefined;
            var hbuf: [1024]u8 = undefined;
            const t = resolveVfsTarget(proc, thr, @truncate(@as(i64, @bitCast(a0))), raw, &hbuf, &cbuf) orelse return -LinuxErr.ENOENT;
            if (t == .host) {
                if (host_c.chmod(t.host.ptr, @truncate(a2)) != 0) return currentNegErrno();
            }
            return 0;
        },
        SYS.fchown, SYS.fchownat => return 0,
        SYS.utimensat => return 0,
        SYS.statfs, SYS.fstatfs => {
            // Minimal Linux struct statfs (120 bytes on aarch64)
            var sfs: [120]u8 = @splat(0);
            std.mem.writeInt(i64, sfs[0..8], 0xEF53, .little); // f_type = EXT4_SUPER_MAGIC
            std.mem.writeInt(i64, sfs[8..16], 4096, .little); // f_bsize
            std.mem.writeInt(u64, sfs[16..24], 1048576, .little); // f_blocks
            std.mem.writeInt(u64, sfs[24..32], 524288, .little); // f_bfree
            std.mem.writeInt(u64, sfs[32..40], 524288, .little); // f_bavail
            std.mem.writeInt(i64, sfs[64..72], 255, .little); // f_namelen
            if (!proc.memWriteBytes(a1, &sfs)) return -LinuxErr.EFAULT;
            return 0;
        },

        SYS.epoll_create1 => return sysEpollCreate1(fdt, @truncate(a0)),
        SYS.epoll_ctl => return sysEpollCtl(proc, fdt, @truncate(@as(i64, @bitCast(a0))), @truncate(a1), @truncate(@as(i64, @bitCast(a2))), a3),
        SYS.epoll_pwait => return sysEpollPwait(proc, fdt, @truncate(@as(i64, @bitCast(a0))), a1, @truncate(@as(i64, @bitCast(a2))), @truncate(@as(i64, @bitCast(a3)))),
        SYS.epoll_pwait2 => {
            var timeout_ms: i32 = -1;
            if (a3 != 0) {
                var ts: LinuxTimespec = undefined;
                if (!proc.memReadBytes(a3, std.mem.asBytes(&ts))) return -LinuxErr.EFAULT;
                const ms128: i128 = @as(i128, ts.tv_sec) * 1000 + @divTrunc(@as(i128, ts.tv_nsec), 1_000_000);
                timeout_ms = @intCast(std.math.clamp(ms128, 0, @as(i128, std.math.maxInt(i32))));
            }
            return sysEpollPwait(proc, fdt, @truncate(@as(i64, @bitCast(a0))), a1, @truncate(@as(i64, @bitCast(a2))), timeout_ms);
        },
        SYS.ppoll => return sysPpoll(proc, fdt, a0, @intCast(a1), a2),
        SYS.pselect6 => return sysPselect6(proc, fdt, @truncate(@as(i64, @bitCast(a0))), a1, a2, a3, a4),

        SYS.socket => return sysSocket(fdt, @truncate(a0), @truncate(a1), @truncate(a2)),
        SYS.socketpair => return sysSocketPair(proc, fdt, @truncate(a0), @truncate(a1), @truncate(a2), a3),
        SYS.bind => return sysSocketAddrCall(proc, thr, fdt, @truncate(@as(i64, @bitCast(a0))), a1, @truncate(a2), .bind),
        SYS.connect => return sysSocketAddrCall(proc, thr, fdt, @truncate(@as(i64, @bitCast(a0))), a1, @truncate(a2), .connect),
        SYS.listen => {
            const slot = fdt.getSlotCopy(@truncate(@as(i64, @bitCast(a0)))) orelse return -LinuxErr.EBADF;
            if (slot.kind != .host_socket) return -LinuxErr.ENOTSOCK;
            return if (host_c.listen(slot.host_fd, @truncate(@as(i64, @bitCast(a1)))) != 0) currentNegErrno() else 0;
        },
        SYS.accept, SYS.accept4 => {
            const flags: u32 = if (sysno == SYS.accept4) @truncate(a3) else 0;
            return sysAccept4(proc, fdt, @truncate(@as(i64, @bitCast(a0))), a1, a2, flags);
        },
        SYS.getsockname, SYS.getpeername => {
            const slot = fdt.getSlotCopy(@truncate(@as(i64, @bitCast(a0)))) orelse return -LinuxErr.EBADF;
            if (slot.kind != .host_socket) return -LinuxErr.ENOTSOCK;
            var hbuf: [256]u8 = @splat(0);
            var hlen: u32 = 256;
            const r = if (sysno == SYS.getsockname)
                host_c.getsockname(slot.host_fd, &hbuf, &hlen)
            else
                host_c.getpeername(slot.host_fd, &hbuf, &hlen);
            if (r != 0) return currentNegErrno();
            return hostSockAddrToGuest(proc, hbuf[0..hlen], a1, a2);
        },
        SYS.sendto => return sysSendto(proc, thr, fdt, @truncate(@as(i64, @bitCast(a0))), a1, @intCast(a2), @truncate(a3), a4, @truncate(a5)),
        SYS.recvfrom => return sysRecvfrom(proc, thr, fdt, @truncate(@as(i64, @bitCast(a0))), a1, @intCast(a2), @truncate(a3), a4, a5),
        SYS.setsockopt => return sysSetsockopt(proc, fdt, @truncate(@as(i64, @bitCast(a0))), @truncate(a1), @truncate(a2), a3, @truncate(a4)),
        SYS.getsockopt => return sysGetsockopt(proc, fdt, @truncate(@as(i64, @bitCast(a0))), @truncate(a1), @truncate(a2), a3, a4),
        SYS.shutdown => {
            const slot = fdt.getSlotCopy(@truncate(@as(i64, @bitCast(a0)))) orelse return -LinuxErr.EBADF;
            if (slot.kind != .host_socket) return -LinuxErr.ENOTSOCK;
            return if (host_c.shutdown(slot.host_fd, @truncate(@as(i64, @bitCast(a1)))) != 0) currentNegErrno() else 0;
        },
        SYS.sendmsg, SYS.recvmsg => return sysSendRecvMsg(proc, thr, fdt, sysno == SYS.sendmsg, @truncate(@as(i64, @bitCast(a0))), a1, @truncate(a2)),
        SYS.sendmmsg, SYS.recvmmsg => return sysSendRecvMmsg(proc, thr, fdt, sysno == SYS.sendmmsg, @truncate(@as(i64, @bitCast(a0))), a1, @truncate(a2), @truncate(a3)),

        SYS.futex => {
            const uaddr = a0;
            const raw_op: u32 = @truncate(a1);
            const op = raw_op & 0x7F; // mask FUTEX_PRIVATE_FLAG (128) & FUTEX_CLOCK_REALTIME (256)
            const val: u32 = @truncate(a2);
            switch (op) {
                0, 9 => { // FUTEX_WAIT, FUTEX_WAIT_BITSET
                    var timeout_ns: ?i64 = null;
                    if (a3 != 0) {
                        var ts: LinuxTimespec = undefined;
                        if (!proc.memReadBytes(a3, std.mem.asBytes(&ts))) return -LinuxErr.EFAULT;
                        const ts_ns: i128 = @as(i128, ts.tv_sec) * 1_000_000_000 + @as(i128, ts.tv_nsec);
                        if (op == 9) { // WAIT_BITSET takes absolute timeout on CLOCK_MONOTONIC or CLOCK_REALTIME (bit 256)
                            const use_realtime = (raw_op & 256) != 0;
                            const now_ns: i128 = if (use_realtime) blk: {
                                var hts: std.c.timespec = undefined;
                                _ = host_c.clock_gettime(0, &hts);
                                break :blk @as(i128, hts.sec) * 1_000_000_000 + @as(i128, hts.nsec);
                            } else @intCast(profiler.nowNs());
                            timeout_ns = @intCast(std.math.clamp(ts_ns - now_ns, 0, std.math.maxInt(i64)));
                        } else {
                            timeout_ns = @intCast(std.math.clamp(ts_ns, 0, std.math.maxInt(i64)));
                        }
                    }
                    const bitset: u32 = if (op == 9) @truncate(a5) else 0xFFFF_FFFF;
                    return proc.futex.wait(proc, uaddr, val, timeout_ns, bitset);
                },
                1, 10 => { // FUTEX_WAKE, FUTEX_WAKE_BITSET
                    const bitset: u32 = if (op == 10) @truncate(a5) else 0xFFFF_FFFF;
                    return proc.futex.wake(uaddr, val, bitset);
                },
                3, 4 => { // FUTEX_REQUEUE, FUTEX_CMP_REQUEUE
                    const req_limit: u32 = @truncate(a3);
                    if (op == 4) {
                        const expected3: u32 = @truncate(a5);
                        const cur = proc.memAtomicLoadU32(uaddr) orelse return -LinuxErr.EFAULT;
                        if (cur != expected3) return -LinuxErr.EAGAIN;
                    }
                    return proc.futex.requeue(uaddr, a4, val, req_limit);
                },
                else => return 0,
            }
        },

        SYS.unshare => return -LinuxErr.EPERM,

        SYS.clone => {
            const CLONE_THREAD: u64 = 0x0001_0000;
            const CLONE_PIDFD: u64 = 0x0000_1000;
            const CLONE_NS_MASK: u64 = 0x7E02_0000;
            if ((a0 & CLONE_NS_MASK) != 0) return -LinuxErr.EPERM;
            if ((a0 & CLONE_PIDFD) != 0) return -LinuxErr.EINVAL;
            if ((a0 & CLONE_THREAD) != 0) {
                return proc.spawnClonedThread(thr, a0, a1, a2, a3, a4);
            } else {
                return proc.spawnVforkExecRunner(thr, a0, a1, a2, a4);
            }
        },
        SYS.clone3 => {
            // struct clone_args { u64 flags, u64 pidfd, u64 child_tid, u64 parent_tid, u64 exit_signal, u64 stack, u64 stack_size, u64 tls }
            var args_buf: [88]u8 = @splat(0);
            const read_n = @min(a1, 64);
            if (!proc.memReadBytes(a0, args_buf[0..read_n])) return -LinuxErr.EFAULT;
            const c_flags = std.mem.readInt(u64, args_buf[0..8], .little);
            const CLONE_PIDFD: u64 = 0x0000_1000;
            const CLONE_NS_MASK: u64 = 0x7E02_0000;
            if ((c_flags & (CLONE_NS_MASK | 0x80)) != 0) return -LinuxErr.EPERM;
            if ((c_flags & CLONE_PIDFD) != 0) return -LinuxErr.EINVAL;
            const c_ctid = std.mem.readInt(u64, args_buf[16..24], .little);
            const c_ptid = std.mem.readInt(u64, args_buf[24..32], .little);
            const c_stack_base = std.mem.readInt(u64, args_buf[40..48], .little);
            const c_stack_sz = std.mem.readInt(u64, args_buf[48..56], .little);
            const c_tls = if (read_n >= 64) std.mem.readInt(u64, args_buf[56..64], .little) else 0;
            const c_sp = c_stack_base +% c_stack_sz;
            if ((c_flags & 0x0001_0000) != 0) {
                return proc.spawnClonedThread(thr, c_flags, c_sp, c_ptid, c_tls, c_ctid);
            } else {
                return proc.spawnVforkExecRunner(thr, c_flags, c_sp, c_ptid, c_ctid);
            }
        },
        SYS.execve => return sysExecve(proc, thr, a0, a1, a2),
        SYS.wait4 => {
            const wpid: i32 = @truncate(@as(i64, @bitCast(a0)));
            const opts: u32 = @truncate(a2);
            const wres = proc.children.waitChild(proc, wpid, opts);
            if (wres.rc > 0) {
                if (a1 != 0 and !proc.memWriteU32(a1, @bitCast(wres.status))) return -LinuxErr.EFAULT;
                if (a3 != 0) {
                    var ru: [144]u8 = @splat(0);
                    _ = proc.memWriteBytes(a3, &ru);
                }
            }
            return wres.rc;
        },
        SYS.waitid => {
            // idtype: 0=P_ALL, 1=P_PID, 2=P_PGID
            const idtype: u32 = @truncate(a0);
            const id_val: i32 = @truncate(@as(i64, @bitCast(a1)));
            const opts: u32 = @truncate(a3);
            const target_pid: i32 = switch (idtype) {
                1 => id_val,
                2 => if (id_val == std.math.minInt(i32)) -1 else -id_val,
                else => -1,
            };
            const wres = proc.children.waitChild(proc, target_pid, opts);
            if (wres.rc > 0) {
                if (a2 != 0) {
                    // siginfo_t zeroed with si_pid at 16, si_uid at 20, and si_status at 24
                    var si: [128]u8 = @splat(0);
                    std.mem.writeInt(i32, si[0..4], 17, .little); // SIGCHLD
                    std.mem.writeInt(i32, si[8..12], 1, .little); // CLD_EXITED
                    std.mem.writeInt(i32, si[16..20], @intCast(wres.rc), .little);
                    std.mem.writeInt(u32, si[20..24], 1000, .little); // si_uid
                    std.mem.writeInt(i32, si[24..28], (wres.status >> 8) & 0xFF, .little);
                    _ = proc.memWriteBytes(a2, &si);
                }
                if (a4 != 0) {
                    var ru: [144]u8 = @splat(0);
                    _ = proc.memWriteBytes(a4, &ru);
                }
            }
            return if (wres.rc > 0) 0 else wres.rc;
        },

        else => return -LinuxErr.ENOSYS,
    }
}

// ============================================================================
// Syscall Sub-Handlers
// ============================================================================

fn setSockBufSizes(fd: c_int) void {
    const sock_level: c_int = if (comptime is_darwin) 0xffff else 1;
    const so_sndbuf: c_int = if (comptime is_darwin) 0x1001 else 7;
    const so_rcvbuf: c_int = if (comptime is_darwin) 0x1002 else 8;
    const sz: c_int = 262144;
    _ = host_c.setsockopt(fd, sock_level, so_sndbuf, &sz, @sizeOf(c_int));
    _ = host_c.setsockopt(fd, sock_level, so_rcvbuf, &sz, @sizeOf(c_int));
}

fn openVirtualPtyMaster(proc: *vm_mod.GuestProcess, fdt: *GuestFdTable, nonblock: bool, cloexec: bool) i64 {
    var sv: [2]c_int = .{ -1, -1 };
    if (host_c.socketpair(1, 1, 0, &sv) != 0) return currentNegErrno();
    for (sv) |sfd| {
        if (comptime is_darwin) {
            const one: c_int = 1;
            _ = host_c.setsockopt(sfd, 0xffff, 0x1022, &one, @sizeOf(c_int)); // SO_NOSIGPIPE
        }
        setSockBufSizes(sfd);
    }
    // Set kernel O_NONBLOCK only on master sv[0] when requested; slave sv[1] stays
    // blocking in kernel and enforces guest O_NONBLOCK via tty_ofd_nonblock + poll.
    if (nonblock) {
        const host_nb: c_int = if (comptime is_linux) 0o4000 else 0x0004;
        const fl = host_c.fcntl(sv[0], 3, @as(c_int, 0));
        if (fl >= 0) _ = host_c.fcntl(sv[0], 4, fl | host_nb);
    }
    const m_ino = hostFdIno(sv[0]);
    const s_ino = hostFdIno(sv[1]);
    const pty_idx = registerVirtualPty(
        sv[1],
        m_ino,
        s_ino,
        proc.tty_rows.load(.acquire),
        proc.tty_cols.load(.acquire),
    );
    fdt.lock.lock();
    const fd = fdt.allocSlotLocked(3) orelse {
        fdt.lock.unlock();
        releasePtyMaster(pty_idx);
        _ = host_c.close(sv[0]);
        return -LinuxErr.EMFILE;
    };
    fdt.slots[@intCast(fd)] = .{
        .kind = .host_file_or_pipe,
        .host_fd = sv[0],
        .host_owned = true,
        .cloexec = cloexec,
        .nonblock = nonblock,
        .is_tty = true,
        .is_pty_master = true,
        .is_virtual_pty = true,
        .pty_index = pty_idx,
        .tty_ofd = fdt.allocTtyOfdLocked(nonblock),
    };
    fdt.paths[@intCast(fd)].set("/dev/ptmx");
    fdt.lock.unlock();
    return fd;
}

fn dupExistingVirtualSlaveFd(fdt: *GuestFdTable, pty_n: u16) c_int {
    fdt.lock.lock();
    defer fdt.lock.unlock();
    for (fdt.slots) |s| {
        if (s.kind != .empty and s.is_tty and !s.is_pty_master and s.is_virtual_pty and s.pty_index == pty_n and s.host_fd >= 0) {
            return host_c.dup(s.host_fd);
        }
    }
    return -1;
}

fn openPtySlaveForGuest(proc: *vm_mod.GuestProcess, fdt: *GuestFdTable, pty_n: u16, nonblock: bool, cloexec: bool) i64 {
    if (pty_n == 0 or pty_n > MaxPtyDevices) return -LinuxErr.ENOENT;
    var sp_buf: [64:0]u8 = @splat(0);
    var is_virt = false;
    var sfd: c_int = -1;
    {
        g_pty_lock.lock();
        const e = &g_pty_entries[pty_n - 1];
        if (!e.active) {
            g_pty_lock.unlock();
            return -LinuxErr.ENOENT;
        }
        is_virt = e.is_virtual;
        if (is_virt) {
            if (e.unclaimed_slave_fd >= 0) {
                sfd = e.unclaimed_slave_fd;
                e.unclaimed_slave_fd = -1;
            }
        } else {
            const n: usize = e.path_len;
            if (n > 0 and n < sp_buf.len) {
                @memcpy(sp_buf[0..n], e.path_buf[0..n]);
                sp_buf[n] = 0;
            }
        }
        g_pty_lock.unlock();
    }
    if (is_virt) {
        if (sfd < 0) {
            sfd = dupExistingVirtualSlaveFd(fdt, pty_n);
            if (sfd < 0 and fdt != &proc.fd_table) {
                sfd = dupExistingVirtualSlaveFd(&proc.fd_table, pty_n);
            }
            if (sfd < 0) return -LinuxErr.EIO;
        }
    } else {
        if (sp_buf[0] == 0) return -LinuxErr.ENOENT;
        const slave_z: [*:0]const u8 = @ptrCast(&sp_buf);
        sfd = host_c.open(slave_z, 2 | (if (is_darwin) @as(c_int, 0x20000) else @as(c_int, 0o400)));
        if (sfd < 0) return currentNegErrno();
        if (nonblock) {
            const host_nb: c_int = if (comptime is_linux) 0o4000 else 0x0004;
            const fl = host_c.fcntl(sfd, 3, @as(c_int, 0));
            if (fl >= 0) _ = host_c.fcntl(sfd, 4, fl | host_nb);
        }
    }
    fdt.lock.lock();
    defer fdt.lock.unlock();
    const gfd = fdt.allocSlotLocked(3) orelse {
        _ = host_c.close(sfd);
        return -LinuxErr.EMFILE;
    };
    fdt.slots[@intCast(gfd)] = .{
        .kind = .host_file_or_pipe,
        .host_fd = sfd,
        .host_owned = true,
        .cloexec = cloexec,
        .nonblock = nonblock,
        .is_tty = true,
        .is_pty_master = false,
        .is_virtual_pty = is_virt,
        .pty_index = pty_n,
        .tty_ofd = fdt.allocTtyOfdLocked(nonblock),
    };
    var gp_buf: [32]u8 = undefined;
    const gp = std.fmt.bufPrint(&gp_buf, "/dev/pts/{d}", .{pty_n}) catch "/dev/pts/1";
    fdt.paths[@intCast(gfd)].set(gp);
    return gfd;
}

fn sysOpenAt(proc: *vm_mod.GuestProcess, thr: *vm_mod.GuestThread, dirfd: i32, path_ptr: u64, lflags: u32, mode: u32) i64 {
    var pbuf: [1024]u8 = undefined;
    const raw = proc.memReadCString(path_ptr, &pbuf) orelse return -LinuxErr.EFAULT;
    var clean_buf: [1024]u8 = undefined;
    var host_buf: [1024]u8 = undefined;
    const target = resolveVfsTarget(proc, thr, dirfd, raw, &host_buf, &clean_buf) orelse return -LinuxErr.ENOENT;

    const fdt = activeFdTable(proc, thr);
    const cloexec = (lflags & 0o2000000) != 0;
    const nonblock = (lflags & 0o4000) != 0;
    const is_dir_flag = (lflags & 0o40000) != 0;

    switch (target) {
        .dev_null, .dev_zero, .dev_urandom => {
            fdt.lock.lock();
            defer fdt.lock.unlock();
            const fd = fdt.allocSlotLocked(3) orelse return -LinuxErr.EMFILE;
            fdt.slots[@intCast(fd)] = .{
                .kind = switch (target) {
                    .dev_null => .dev_null,
                    .dev_zero => .dev_zero,
                    else => .dev_urandom,
                },
                .cloexec = cloexec,
                .nonblock = nonblock,
            };
            fdt.paths[@intCast(fd)].set(std.mem.sliceTo(raw, 0));
            return fd;
        },
        .dev_tty => {
            if (!proc.has_tty) return -LinuxErr.ENXIO;
            const rfd = if (proc.tty_in_fd >= 0) host_c.dup(proc.tty_in_fd) else host_c.open("/dev/null", 0);
            if (rfd < 0) return currentNegErrno();
            const wfd = if (proc.tty_out_fd >= 0) host_c.dup(proc.tty_out_fd) else host_c.open("/dev/null", 1);
            if (wfd < 0) {
                _ = host_c.close(rfd);
                return currentNegErrno();
            }
            // Do not set host O_NONBLOCK on shared TTY socketpair descriptors; per-slot
            // non-blocking behavior is enforced via poll(..., 0) using `slot.nonblock`.
            fdt.lock.lock();
            defer fdt.lock.unlock();
            const fd = fdt.allocSlotLocked(3) orelse {
                _ = host_c.close(rfd);
                _ = host_c.close(wfd);
                return -LinuxErr.EMFILE;
            };
            fdt.slots[@intCast(fd)] = .{
                .kind = .host_file_or_pipe,
                .host_fd = rfd,
                .write_fd = wfd,
                .host_owned = true,
                .cloexec = cloexec,
                .nonblock = nonblock,
                .is_tty = true,
                .tty_ofd = fdt.allocTtyOfdLocked(nonblock),
            };
            fdt.paths[@intCast(fd)].set("/dev/tty");
            return fd;
        },
        .dev_ptmx => {
            if (comptime is_ios) return openVirtualPtyMaster(proc, fdt, nonblock, cloexec);
            if (g_force_virtual_pty.load(.acquire)) return openVirtualPtyMaster(proc, fdt, nonblock, cloexec);
            var sbuf: [128:0]u8 = @splat(0);
            const mfd_opt: ?c_int = if (comptime is_darwin) blk: {
                const f = host_c.posix_openpt(0x2 | 0x20000); // O_RDWR | O_NOCTTY
                if (f < 0) break :blk null;
                if (host_c.grantpt(f) != 0 or host_c.unlockpt(f) != 0 or host_c.ptsname_r(f, &sbuf, sbuf.len) != 0) {
                    _ = host_c.close(f);
                    break :blk null;
                }
                break :blk f;
            } else blk: {
                const f = host_c.open("/dev/ptmx", 2 | 0o400); // O_RDWR | O_NOCTTY
                if (f < 0) break :blk null;
                if (host_c.grantpt(f) != 0 or host_c.unlockpt(f) != 0 or host_c.ptsname_r(f, &sbuf, sbuf.len) != 0) {
                    _ = host_c.close(f);
                    break :blk null;
                }
                break :blk f;
            };
            const mfd = mfd_opt orelse return openVirtualPtyMaster(proc, fdt, nonblock, cloexec);
            if (nonblock) {
                const host_nb: c_int = if (comptime is_linux) 0o4000 else 0x0004;
                const fl = host_c.fcntl(mfd, 3, @as(c_int, 0));
                if (fl >= 0) _ = host_c.fcntl(mfd, 4, fl | host_nb);
            }
            const slave_path = std.mem.sliceTo(&sbuf, 0);
            const pty_idx = registerPtySlave(slave_path, proc.tty_rows.load(.acquire), proc.tty_cols.load(.acquire));
            fdt.lock.lock();
            defer fdt.lock.unlock();
            const fd = fdt.allocSlotLocked(3) orelse {
                _ = host_c.close(mfd);
                releasePtyMaster(pty_idx);
                return -LinuxErr.EMFILE;
            };
            fdt.slots[@intCast(fd)] = .{
                .kind = .host_file_or_pipe,
                .host_fd = mfd,
                .host_owned = true,
                .cloexec = cloexec,
                .nonblock = nonblock,
                .is_tty = true,
                .is_pty_master = true,
                .is_virtual_pty = false,
                .pty_index = pty_idx,
                .tty_ofd = fdt.allocTtyOfdLocked(nonblock),
            };
            fdt.paths[@intCast(fd)].set("/dev/ptmx");
            return fd;
        },
        .dev_pts_n => |pty_n| return openPtySlaveForGuest(proc, fdt, pty_n, nonblock, cloexec),
        .guest_dup_fd => |gfd| {
            const new_fd = sysDupRange(fdt, @intCast(gfd), 3, cloexec);
            if (new_fd >= 0 and nonblock) {
                fdt.lock.lock();
                fdt.setSlotNonblockLocked(&fdt.slots[@intCast(new_fd)], true);
                fdt.lock.unlock();
            }
            return new_fd;
        },
        .synthetic_bytes => |bytes| {
            if ((lflags & 0o3) != 0) return -LinuxErr.EACCES;
            fdt.lock.lock();
            defer fdt.lock.unlock();
            const fd = fdt.allocSlotLocked(3) orelse return -LinuxErr.EMFILE;
            fdt.slots[@intCast(fd)] = .{
                .kind = .synthetic_mem,
                .mem_bytes = bytes,
                .mem_owned = false,
                .cloexec = cloexec,
            };
            fdt.paths[@intCast(fd)].set("/proc/synthetic");
            return fd;
        },
        .synthetic_exec => {
            if ((lflags & 0o3) != 0) return -LinuxErr.EACCES;
            fdt.lock.lock();
            defer fdt.lock.unlock();
            const fd = fdt.allocSlotLocked(3) orelse return -LinuxErr.EMFILE;
            fdt.slots[@intCast(fd)] = .{
                .kind = .synthetic_mem,
                .mem_bytes = "#!/bin/sh\n",
                .mem_owned = false,
                .cloexec = cloexec,
            };
            fdt.paths[@intCast(fd)].set(std.mem.sliceTo(raw, 0));
            return fd;
        },
        .proc_self_link, .proc_dir => {
            fdt.lock.lock();
            defer fdt.lock.unlock();
            const fd = fdt.allocSlotLocked(3) orelse return -LinuxErr.EMFILE;
            fdt.slots[@intCast(fd)] = .{
                .kind = .synthetic_mem,
                .mem_bytes = "",
                .mem_owned = false,
                .is_dir = true,
                .cloexec = cloexec,
            };
            fdt.paths[@intCast(fd)].set("/proc");
            return fd;
        },
        .proc_self_maps, .proc_pid_stat, .proc_pid_status, .proc_pid_cmdline => {
            if ((lflags & 0o3) != 0) return -LinuxErr.EACCES;
            const alloc = std.heap.c_allocator;
            const mem_bytes: []u8 = switch (target) {
                .proc_self_maps => proc.formatProcMapsAlloc(alloc) catch return -LinuxErr.ENOMEM,
                .proc_pid_stat => |pid_v| formatProcStatAlloc(proc, pid_v, alloc) catch return -LinuxErr.ENOMEM,
                .proc_pid_status => |pid_v| formatProcStatusAlloc(proc, pid_v, alloc) catch return -LinuxErr.ENOMEM,
                .proc_pid_cmdline => |pid_v| formatProcCmdlineAlloc(proc, pid_v, alloc) catch return -LinuxErr.ENOMEM,
                else => unreachable,
            };
            fdt.lock.lock();
            defer fdt.lock.unlock();
            const fd = fdt.allocSlotLocked(3) orelse {
                alloc.free(mem_bytes);
                return -LinuxErr.EMFILE;
            };
            fdt.slots[@intCast(fd)] = .{
                .kind = .synthetic_mem,
                .mem_bytes = mem_bytes,
                .mem_owned = true,
                .cloexec = cloexec,
            };
            fdt.paths[@intCast(fd)].set(std.mem.sliceTo(raw, 0));
            return fd;
        },
        .proc_self_exe => {
            var exe_buf: [1024]u8 = undefined;
            const ez = bundle.bufPrintZ(&exe_buf, "{s}", .{proc.exeSlice()}) catch return -LinuxErr.ENOENT;
            const hfd = host_c.open(ez.ptr, 0);
            if (hfd < 0) return currentNegErrno();
            fdt.lock.lock();
            defer fdt.lock.unlock();
            const fd = fdt.allocSlotLocked(3) orelse {
                _ = host_c.close(hfd);
                return -LinuxErr.EMFILE;
            };
            fdt.slots[@intCast(fd)] = .{
                .kind = .host_file_or_pipe,
                .host_fd = hfd,
                .host_owned = true,
                .cloexec = cloexec,
            };
            fdt.paths[@intCast(fd)].set(ez);
            return fd;
        },
        .host => |hz| {
            const hflags = linuxOpenFlagsToHost(lflags);
            const hfd = host_c.open(hz.ptr, hflags, @as(c_uint, if (mode == 0) 0o644 else mode));
            if (hfd < 0) return currentNegErrno();
            const is_dir = is_dir_flag or fs_util.isDirectoryOnDisk(hz.ptr);
            fdt.lock.lock();
            defer fdt.lock.unlock();
            const fd = fdt.allocSlotLocked(3) orelse {
                _ = host_c.close(hfd);
                return -LinuxErr.EMFILE;
            };
            fdt.slots[@intCast(fd)] = .{
                .kind = .host_file_or_pipe,
                .host_fd = hfd,
                .host_owned = true,
                .cloexec = cloexec,
                .nonblock = nonblock,
                .is_dir = is_dir,
            };
            fdt.paths[@intCast(fd)].set(hz);
            return fd;
        },
    }
}

fn sysDupRange(fdt: *GuestFdTable, old_fd: i32, min_fd: usize, cloexec: bool) i64 {
    if (old_fd < 0 or old_fd >= @as(i32, @intCast(MaxGuestFds))) return -LinuxErr.EBADF;
    fdt.lock.lock();
    defer fdt.lock.unlock();
    const src = &fdt.slots[@intCast(old_fd)];
    if (src.kind == .empty) return -LinuxErr.EBADF;
    const new_fd = fdt.allocSlotLocked(min_fd) orelse return -LinuxErr.EMFILE;
    if (!GuestFdTable.copyFdSlotInPlace(&fdt.slots[@intCast(new_fd)], src, cloexec, true)) {
        fdt.paths[@intCast(new_fd)].len = 0;
        return currentNegErrno();
    }
    if (src.kind == .epoll) fdt.epoll_count +|= 1;
    fdt.paths[@intCast(new_fd)].set(fdt.paths[@intCast(old_fd)].slice());
    return new_fd;
}

fn sysDup3(fdt: *GuestFdTable, old_fd: i32, new_fd: i32, flags: u32) i64 {
    if (old_fd < 0 or old_fd >= @as(i32, @intCast(MaxGuestFds))) return -LinuxErr.EBADF;
    if (new_fd < 0 or new_fd >= @as(i32, @intCast(MaxGuestFds))) return -LinuxErr.EBADF;
    if (old_fd == new_fd) {
        if (fdt.getSlotCopy(old_fd) == null) return -LinuxErr.EBADF;
        if (flags != 0) return -LinuxErr.EINVAL;
        return new_fd;
    }
    fdt.lock.lock();
    defer fdt.lock.unlock();
    const src = &fdt.slots[@intCast(old_fd)];
    if (src.kind == .empty) return -LinuxErr.EBADF;
    fdt.closeSlotLocked(@intCast(new_fd));
    if (!GuestFdTable.copyFdSlotInPlace(&fdt.slots[@intCast(new_fd)], src, (flags & 0o2000000) != 0, true)) {
        return currentNegErrno();
    }
    if (src.kind == .epoll) fdt.epoll_count +|= 1;
    fdt.paths[@intCast(new_fd)].set(fdt.paths[@intCast(old_fd)].slice());
    return new_fd;
}

fn sysPipe2(proc: *vm_mod.GuestProcess, fdt: *GuestFdTable, pipefd_ptr: u64, flags: u32) i64 {
    var hfds: [2]c_int = undefined;
    if (host_c.pipe(&hfds) != 0) return currentNegErrno();
    const nonblock = (flags & 0o4000) != 0;
    const cloexec = (flags & 0o2000000) != 0;
    for (hfds) |h| {
        if (comptime is_darwin) {
            _ = host_c.fcntl(h, 73, @as(c_int, 1)); // F_SETNOSIGPIPE
        }
        if (nonblock) {
            const fl = host_c.fcntl(h, 3, @as(c_int, 0));
            if (fl >= 0) _ = host_c.fcntl(h, 4, fl | @as(c_int, 0x0004));
        }
    }

    fdt.lock.lock();
    defer fdt.lock.unlock();
    const g0 = fdt.allocSlotLocked(3) orelse {
        _ = host_c.close(hfds[0]);
        _ = host_c.close(hfds[1]);
        return -LinuxErr.EMFILE;
    };
    fdt.slots[@intCast(g0)] = .{ .kind = .host_file_or_pipe, .host_fd = hfds[0], .host_owned = true, .cloexec = cloexec, .nonblock = nonblock };
    const g1 = fdt.allocSlotLocked(3) orelse {
        GuestFdTable.closeEntry(&fdt.slots[@intCast(g0)]);
        _ = host_c.close(hfds[1]);
        return -LinuxErr.EMFILE;
    };
    fdt.slots[@intCast(g1)] = .{ .kind = .host_file_or_pipe, .host_fd = hfds[1], .host_owned = true, .cloexec = cloexec, .nonblock = nonblock };

    var out_fds = [2]i32{ g0, g1 };
    if (!proc.memWriteBytes(pipefd_ptr, std.mem.asBytes(&out_fds))) {
        GuestFdTable.closeEntry(&fdt.slots[@intCast(g0)]);
        GuestFdTable.closeEntry(&fdt.slots[@intCast(g1)]);
        return -LinuxErr.EFAULT;
    }
    return 0;
}

fn sysEventFd2(fdt: *GuestFdTable, initval: u32, flags: u32) i64 {
    var hfds: [2]c_int = undefined;
    if (host_c.pipe(&hfds) != 0) return currentNegErrno();
    for (hfds) |h| {
        const fl = host_c.fcntl(h, 3, @as(c_int, 0));
        if (fl >= 0) _ = host_c.fcntl(h, 4, fl | @as(c_int, 0x0004));
    }
    if (initval > 0) {
        const b: [1]u8 = .{1};
        _ = host_c.write(hfds[1], &b, 1);
    }
    fdt.lock.lock();
    defer fdt.lock.unlock();
    const gfd = fdt.allocSlotLocked(3) orelse {
        _ = host_c.close(hfds[0]);
        _ = host_c.close(hfds[1]);
        return -LinuxErr.EMFILE;
    };
    fdt.slots[@intCast(gfd)] = .{
        .kind = .eventfd,
        .host_fd = hfds[0],
        .write_fd = hfds[1],
        .host_owned = true,
        .cloexec = (flags & 0o2000000) != 0,
        .nonblock = (flags & 0o4000) != 0,
        .efd_val = initval,
        .efd_sem = (flags & 1) != 0,
    };
    return gfd;
}

fn sysFlock(proc: *vm_mod.GuestProcess, fdt: *GuestFdTable, fd: i32, op: c_int) i64 {
    const slot = fdt.getSlotCopy(fd) orelse return -LinuxErr.EBADF;
    if (slot.kind != .host_file_or_pipe or slot.host_fd < 0) return 0;
    const is_blocking = (op & 4) == 0 and (op & 8) == 0;
    if (!is_blocking) {
        return if (host_c.flock(slot.host_fd, op) != 0) currentNegErrno() else 0;
    }
    while (true) {
        if (proc.cancelRequested()) return -LinuxErr.EINTR;
        if (host_c.flock(slot.host_fd, op | 4) == 0) return 0;
        const err = std.c._errno().*;
        const is_again = if (is_darwin) (err == 35) else (err == 11);
        if (is_again) {
            var hts = std.c.timespec{ .sec = 0, .nsec = 20_000_000 };
            _ = host_c.nanosleep(&hts, null);
            continue;
        }
        if (err == 4) continue;
        return darwinErrnoToLinux(err);
    }
}

fn sysFcntl(proc: *vm_mod.GuestProcess, fdt: *GuestFdTable, fd: i32, cmd: i32, arg: u64) i64 {
    if (cmd == 0 or cmd == 1030) {
        const min_i: i32 = @truncate(@as(i64, @bitCast(arg)));
        if (min_i < 0 or min_i >= @as(i32, @intCast(MaxGuestFds))) return -LinuxErr.EINVAL;
        return sysDupRange(fdt, fd, @intCast(min_i), cmd == 1030);
    }

    if (fd < 0 or fd >= @as(i32, @intCast(MaxGuestFds))) return -LinuxErr.EBADF;
    fdt.lock.lock();
    defer fdt.lock.unlock();
    const slot = &fdt.slots[@intCast(fd)];
    if (slot.kind == .empty) return -LinuxErr.EBADF;

    switch (cmd) {
        1 => return @intFromBool(slot.cloexec), // F_GETFD
        2 => { // F_SETFD
            slot.cloexec = (arg & 1) != 0;
            return 0;
        },
        3 => return if (fdt.isSlotNonblockLocked(slot)) 0o4000 else 0, // F_GETFL
        4 => { // F_SETFL
            const nb = (arg & 0o4000) != 0;
            fdt.setSlotNonblockLocked(slot, nb);
            return 0;
        },
        5, 6, 7, 12, 13, 14 => { // Linux F_GETLK=5, F_SETLK=6, F_SETLKW=7 (+64bit 12,13,14)
            if (slot.kind != .host_file_or_pipe or slot.host_fd < 0) return 0;
            var lbuf: [32]u8 = undefined;
            if (!proc.memReadBytes(arg, &lbuf)) return -LinuxErr.EFAULT;
            const linux_type = std.mem.readInt(i16, lbuf[0..2], .little);
            const host_type: i16 = if (comptime is_darwin) switch (linux_type) {
                0 => 1, // F_RDLCK: Linux 0 -> Darwin 1
                1 => 3, // F_WRLCK: Linux 1 -> Darwin 3
                2 => 2, // F_UNLCK: Linux 2 -> Darwin 2
                else => return -LinuxErr.EINVAL,
            } else linux_type;
            var hflock = HostFlock{
                .l_type = host_type,
                .l_whence = @bitCast(std.mem.readInt(u16, lbuf[2..4], .little)),
                .l_start = std.mem.readInt(i64, lbuf[8..16], .little),
                .l_len = std.mem.readInt(i64, lbuf[16..24], .little),
                .l_pid = std.mem.readInt(i32, lbuf[24..28], .little),
            };
            const hcmd: c_int = switch (cmd) {
                5, 12 => 7, // Darwin F_GETLK
                6, 13 => 8, // Darwin F_SETLK
                else => 9, // Darwin F_SETLKW
            };
            if (host_c.fcntl(slot.host_fd, hcmd, &hflock) != 0) return currentNegErrno();
            if (cmd == 5 or cmd == 12) {
                const out_linux_type: i16 = if (comptime is_darwin) switch (hflock.l_type) {
                    1 => 0,
                    3 => 1,
                    2 => 2,
                    else => hflock.l_type,
                } else hflock.l_type;
                std.mem.writeInt(i16, lbuf[0..2], out_linux_type, .little);
                std.mem.writeInt(i16, lbuf[2..4], hflock.l_whence, .little);
                std.mem.writeInt(i64, lbuf[8..16], hflock.l_start, .little);
                std.mem.writeInt(i64, lbuf[16..24], hflock.l_len, .little);
                std.mem.writeInt(i32, lbuf[24..28], hflock.l_pid, .little);
                _ = proc.memWriteBytes(arg, &lbuf);
            }
            return 0;
        },
        else => return 0,
    }
}

fn waitFdReadableOrCancel(proc: *vm_mod.GuestProcess, host_fd: c_int, nonblock: bool) ?i64 {
    if (host_fd < 0) return -LinuxErr.EBADF;
    while (true) {
        if (proc.cancelRequested()) return -LinuxErr.EINTR;
        var pfd = HostPollFd{ .fd = host_fd, .events = 0x0001, .revents = 0 };
        const prc = host_c.poll(@ptrCast(&pfd), 1, if (nonblock) 0 else 50);
        if (prc > 0) return null; // readable, HUP, or ERR
        if (prc == 0) {
            if (nonblock) return -LinuxErr.EAGAIN;
            continue;
        }
        const err = std.c._errno().*;
        if (err == 4) continue; // EINTR
        return darwinErrnoToLinux(err);
    }
}

fn sysIoctl(proc: *vm_mod.GuestProcess, thr: *vm_mod.GuestThread, fdt: *GuestFdTable, fd: i32, req: u64, arg: u64) i64 {
    const slot = fdt.getSlotCopy(fd) orelse return -LinuxErr.EBADF;
    const in_vfork = (thr.vfork_state != null);
    const req32: u32 = @truncate(req);
    switch (req32) {
        0x5451, 0x5450 => { // FIOCLEX / FIONCLEX
            fdt.lock.lock();
            if (fd >= 0 and fd < @as(i32, @intCast(MaxGuestFds))) {
                fdt.slots[@intCast(fd)].cloexec = (req32 == 0x5451);
            }
            fdt.lock.unlock();
            return 0;
        },
        0x5421 => { // FIONBIO
            const val = proc.memReadU32(arg) orelse return -LinuxErr.EFAULT;
            const nb = (val != 0);
            fdt.lock.lock();
            if (fd >= 0 and fd < @as(i32, @intCast(MaxGuestFds)) and fdt.slots[@intCast(fd)].kind != .empty) {
                fdt.setSlotNonblockLocked(&fdt.slots[@intCast(fd)], nb);
            }
            fdt.lock.unlock();
            return 0;
        },
        0x541B => { // FIONREAD / TIOCINQ
            if (slot.kind == .host_file_or_pipe or slot.kind == .host_socket) {
                const readable: u32 = if (waitFdReadableOrCancel(proc, slot.host_fd, true) == null) 1 else 0;
                if (!proc.memWriteU32(arg, readable)) return -LinuxErr.EFAULT;
                return 0;
            }
            if (!proc.memWriteU32(arg, 0)) return -LinuxErr.EFAULT;
            return 0;
        },
        0x5411 => { // TIOCOUTQ
            if (!proc.memWriteU32(arg, 0)) return -LinuxErr.EFAULT;
            return 0;
        },
        0x8004_5430 => { // TIOCGPTN
            if (slot.pty_index == 0) return -LinuxErr.ENOTTY;
            if (!proc.memWriteU32(arg, @intCast(slot.pty_index))) return -LinuxErr.EFAULT;
            return 0;
        },
        0x4004_5431 => { // TIOCSPTLCK
            if (slot.pty_index == 0) return -LinuxErr.ENOTTY;
            return 0;
        },
        0x8004_5439 => { // TIOCGPTLCK
            if (slot.pty_index == 0) return -LinuxErr.ENOTTY;
            if (!proc.memWriteU32(arg, 0)) return -LinuxErr.EFAULT;
            return 0;
        },
        0x5441 => { // TIOCGPTPEER
            if (!slot.is_pty_master or slot.pty_index == 0) return -LinuxErr.ENOTTY;
            const o_flags: u32 = @truncate(arg);
            return openPtySlaveForGuest(proc, fdt, slot.pty_index, (o_flags & 0o4000) != 0, (o_flags & 0o2000000) != 0);
        },
        0x5413 => { // TIOCGWINSZ
            if (!slot.is_tty) return -LinuxErr.ENOTTY;
            if (comptime is_darwin) {
                if (!slot.is_virtual_pty and slot.host_fd >= 0 and (slot.pty_index > 0 or host_c.isatty(slot.host_fd) != 0)) {
                    var hws: LinuxWinsize = .{};
                    if (host_c.ioctl(slot.host_fd, 0x4008_7468, &hws) == 0 and hws.ws_row > 0 and hws.ws_col > 0) {
                        if (!proc.memWriteBytes(arg, std.mem.asBytes(&hws))) return -LinuxErr.EFAULT;
                        return 0;
                    }
                }
            }
            const ws = if (slot.pty_index > 0)
                getPtyWinsize(slot.pty_index)
            else
                LinuxWinsize{
                    .ws_row = proc.tty_rows.load(.acquire),
                    .ws_col = proc.tty_cols.load(.acquire),
                };
            if (!proc.memWriteBytes(arg, std.mem.asBytes(&ws))) return -LinuxErr.EFAULT;
            return 0;
        },
        0x5414 => { // TIOCSWINSZ
            if (!slot.is_tty) return -LinuxErr.ENOTTY;
            var ws: LinuxWinsize = undefined;
            if (proc.memReadBytes(arg, std.mem.asBytes(&ws))) {
                if (slot.pty_index > 0) {
                    setPtyWinsize(slot.pty_index, ws);
                    if (comptime is_darwin) {
                        if (!slot.is_virtual_pty and slot.host_fd >= 0) {
                            _ = host_c.ioctl(slot.host_fd, 0x8008_7467, &ws);
                        }
                    }
                    return 0;
                }
                if (in_vfork) return 0;
                if (comptime is_darwin) {
                    if (slot.host_fd >= 0 and host_c.isatty(slot.host_fd) != 0) {
                        _ = host_c.ioctl(slot.host_fd, 0x8008_7467, &ws);
                        return 0;
                    }
                }
                if (ws.ws_row > 0) proc.tty_rows.store(ws.ws_row, .release);
                if (ws.ws_col > 0) proc.tty_cols.store(ws.ws_col, .release);
            }
            return 0;
        },
        0x5401 => { // TCGETS
            if (!slot.is_tty) return -LinuxErr.ENOTTY;
            const t = if (slot.pty_index > 0) getPtyTermios(slot.pty_index) else proc.tty_termios;
            if (!proc.memWriteBytes(arg, std.mem.asBytes(&t))) return -LinuxErr.EFAULT;
            return 0;
        },
        0x5402, 0x5403, 0x5404 => { // TCSETS, TCSETSW, TCSETSF
            if (!slot.is_tty) return -LinuxErr.ENOTTY;
            var t1: LinuxKernelTermios = undefined;
            if (proc.memReadBytes(arg, std.mem.asBytes(&t1))) {
                if (slot.pty_index > 0) {
                    setPtyTermios(slot.pty_index, t1);
                } else if (!in_vfork) {
                    proc.tty_termios = t1;
                }
            }
            return 0;
        },
        0x802C_542A => { // TCGETS2 (44 bytes)
            if (!slot.is_tty) return -LinuxErr.ENOTTY;
            const t = if (slot.pty_index > 0) getPtyTermios(slot.pty_index) else proc.tty_termios;
            var t2: [44]u8 = @splat(0);
            @memcpy(t2[0..36], std.mem.asBytes(&t));
            std.mem.writeInt(u32, t2[36..40], 38400, .little);
            std.mem.writeInt(u32, t2[40..44], 38400, .little);
            if (!proc.memWriteBytes(arg, &t2)) return -LinuxErr.EFAULT;
            return 0;
        },
        0x402C_542B, 0x402C_542C, 0x402C_542D => { // TCSETS2, TCSETSW2, TCSETSF2
            if (!slot.is_tty) return -LinuxErr.ENOTTY;
            var t1: LinuxKernelTermios = undefined;
            if (!proc.memReadBytes(arg, std.mem.asBytes(&t1))) return -LinuxErr.EFAULT;
            if (slot.pty_index > 0) {
                setPtyTermios(slot.pty_index, t1);
            } else if (!in_vfork) {
                proc.tty_termios = t1;
            }
            return 0;
        },
        0x5409, 0x540A, 0x540B, 0x540E, 0x5420, 0x5422, 0x5437 => { // TCSBRK, TCXONC, TCFLSH, TIOCSCTTY, TIOCPKT, TIOCNOTTY, TIOCVHANGUP
            if (!slot.is_tty) return -LinuxErr.ENOTTY;
            return 0;
        },
        0x5429 => { // TIOCGSID
            if (!slot.is_tty) return -LinuxErr.ENOTTY;
            if (!proc.memWriteU32(arg, proc.pid)) return -LinuxErr.EFAULT;
            return 0;
        },
        0x540F, 0x5410 => { // TIOCGPGRP / TIOCSPGRP
            if (!slot.is_tty) return -LinuxErr.ENOTTY;
            if (req32 == 0x540F) _ = proc.memWriteU32(arg, proc.pgid);
            return 0;
        },
        else => return -LinuxErr.ENOTTY,
    }
}

noinline fn fillGuestZero(proc: *vm_mod.GuestProcess, buf_ptr: u64, eff_len: usize) i64 {
    var z: [4096]u8 = @splat(0);
    var rem = eff_len;
    var pos: u64 = 0;
    while (rem > 0) {
        const c = @min(rem, z.len);
        if (!proc.memWriteBytesWritable(buf_ptr +% pos, z[0..c])) return -LinuxErr.EFAULT;
        rem -= c;
        pos += c;
    }
    return @intCast(eff_len);
}

noinline fn readGuestUrandom(proc: *vm_mod.GuestProcess, buf_ptr: u64, eff_len: usize) i64 {
    var tmp: [32768]u8 = undefined;
    const max_chunk = @min(eff_len, tmp.len);
    fillRandomBytes(tmp[0..max_chunk]);
    if (!proc.memWriteBytesWritable(buf_ptr, tmp[0..max_chunk])) return -LinuxErr.EFAULT;
    return @intCast(max_chunk);
}

noinline fn sysReadHostBounce(
    proc: *vm_mod.GuestProcess,
    slot: *const GuestFd,
    buf_ptr: u64,
    eff_len: usize,
    offset_opt: ?i64,
) i64 {
    var tmp: [32768]u8 = undefined;
    const max_chunk = @min(eff_len, tmp.len);
    if (offset_opt) |off| {
        const n = host_c.pread(slot.host_fd, &tmp, max_chunk, off);
        if (n < 0) return currentNegErrno();
        const un: usize = @intCast(n);
        if (un > 0 and !proc.memWriteBytesWritable(buf_ptr, tmp[0..un])) return -LinuxErr.EFAULT;
        return @intCast(un);
    }
    while (true) {
        if (!slot.nonblock or slot.is_tty) {
            if (waitFdReadableOrCancel(proc, slot.host_fd, slot.nonblock)) |err_rc| return err_rc;
        }
        const n = host_c.read(slot.host_fd, &tmp, max_chunk);
        if (n < 0) {
            const err = std.c._errno().*;
            if (err == 4) {
                if (proc.cancelRequested()) return -LinuxErr.EINTR;
                continue;
            }
            const is_again = if (is_darwin) (err == 35) else (err == 11);
            if (is_again and !slot.nonblock) continue;
            return darwinErrnoToLinux(err);
        }
        const un: usize = @intCast(n);
        if (un > 0 and !proc.memWriteBytesWritable(buf_ptr, tmp[0..un])) return -LinuxErr.EFAULT;
        return @intCast(un);
    }
}

fn sysRead(proc: *vm_mod.GuestProcess, thr: *vm_mod.GuestThread, fdt: *GuestFdTable, fd: i32, buf_ptr: u64, len: usize, offset_opt: ?i64) i64 {
    const eff_len = @min(len, @as(usize, std.math.maxInt(isize)));
    if (eff_len == 0) return 0;
    const slot = fdt.getSlotCopy(fd) orelse return -LinuxErr.EBADF;

    switch (slot.kind) {
        .dev_null => return 0,
        .dev_zero => return fillGuestZero(proc, buf_ptr, eff_len),
        .dev_urandom => return readGuestUrandom(proc, buf_ptr, eff_len),
        .synthetic_mem => {
            fdt.lock.lock();
            defer fdt.lock.unlock();
            const s = &fdt.slots[@intCast(fd)];
            const bytes = s.mem_bytes orelse "";
            if (s.mem_pos >= bytes.len) return 0;
            const avail = bytes[s.mem_pos..];
            const n = @min(eff_len, avail.len);
            if (!proc.memWriteBytesWritable(buf_ptr, avail[0..n])) return -LinuxErr.EFAULT;
            s.mem_pos += n;
            return @intCast(n);
        },
        .eventfd => {
            if (eff_len < 8) return -LinuxErr.EINVAL;
            fdt.lock.lock();
            const s = &fdt.slots[@intCast(fd)];
            if (s.efd_val == 0) {
                fdt.lock.unlock();
                if (s.nonblock) return -LinuxErr.EAGAIN;
                // Wait briefly on pipe then retry
                var pfd = HostPollFd{ .fd = s.host_fd, .events = 1 };
                _ = host_c.poll(@ptrCast(&pfd), 1, 50);
                if (proc.cancelRequested()) return -LinuxErr.EINTR;
                fdt.lock.lock();
                if (s.efd_val == 0) {
                    fdt.lock.unlock();
                    return -LinuxErr.EAGAIN;
                }
            }
            const out_val: u64 = if (s.efd_sem) 1 else s.efd_val;
            s.efd_val -= out_val;
            if (s.efd_val == 0 and s.host_fd >= 0) {
                var drain: [64]u8 = undefined;
                while (host_c.read(s.host_fd, &drain, drain.len) > 0) {}
            }
            fdt.lock.unlock();
            var eb: [8]u8 = undefined;
            std.mem.writeInt(u64, &eb, out_val, .little);
            if (!proc.memWriteBytesWritable(buf_ptr, &eb)) return -LinuxErr.EFAULT;
            return 8;
        },
        .host_file_or_pipe, .host_socket => {
            const page_off: usize = @intCast(buf_ptr & vm_mod.PageMask);
            if (offset_opt == null and eff_len <= vm_mod.PageSize - page_off) {
                if (thr.translateWritePage(buf_ptr & ~vm_mod.PageMask)) |hp| {
                    while (true) {
                        if (!slot.nonblock or slot.is_tty) {
                            if (waitFdReadableOrCancel(proc, slot.host_fd, slot.nonblock)) |err_rc| return err_rc;
                        }
                        const n = host_c.read(slot.host_fd, hp + page_off, eff_len);
                        if (n >= 0) return @intCast(n);
                        const err = std.c._errno().*;
                        if (err == 4) {
                            if (proc.cancelRequested()) return -LinuxErr.EINTR;
                            continue;
                        }
                        const is_again = if (is_darwin) (err == 35) else (err == 11);
                        if (is_again and !slot.nonblock) continue;
                        return darwinErrnoToLinux(err);
                    }
                }
            }
            return sysReadHostBounce(proc, &slot, buf_ptr, eff_len, offset_opt);
        },
        else => return -LinuxErr.EBADF,
    }
}

noinline fn sysWriteHostBounce(
    proc: *vm_mod.GuestProcess,
    nonblock: bool,
    is_tty: bool,
    wfd: c_int,
    buf_ptr: u64,
    eff_len: usize,
    offset_opt: ?i64,
) i64 {
    var tmp: [32768]u8 = undefined;
    const chunk = @min(eff_len, tmp.len);
    if (!proc.memReadBytes(buf_ptr, tmp[0..chunk])) return -LinuxErr.EFAULT;
    if (offset_opt) |off| {
        const n = host_c.pwrite(wfd, &tmp, chunk, off);
        if (n < 0) return currentNegErrno();
        return @intCast(n);
    }
    while (true) {
        if (is_tty and nonblock) {
            var wpfd = HostPollFd{ .fd = wfd, .events = 0x0004, .revents = 0 };
            if (host_c.poll(@ptrCast(&wpfd), 1, 0) == 0) return -LinuxErr.EAGAIN;
        }
        const n = host_c.write(wfd, &tmp, chunk);
        if (n >= 0) return @intCast(n);
        const err = std.c._errno().*;
        const is_again = if (is_darwin) (err == 35) else (err == 11);
        if ((is_again or err == 4) and !nonblock) {
            if (proc.cancelRequested()) return -LinuxErr.EINTR;
            var pfd = HostPollFd{ .fd = wfd, .events = 0x0004, .revents = 0 };
            _ = host_c.poll(@ptrCast(&pfd), 1, 50);
            continue;
        }
        return darwinErrnoToLinux(err);
    }
}

fn sysWrite(proc: *vm_mod.GuestProcess, thr: *vm_mod.GuestThread, fdt: *GuestFdTable, fd: i32, buf_ptr: u64, len: usize, offset_opt: ?i64) i64 {
    const eff_len = @min(len, @as(usize, std.math.maxInt(isize)));
    if (eff_len == 0) return 0;
    const slot = fdt.getSlotCopy(fd) orelse return -LinuxErr.EBADF;

    switch (slot.kind) {
        .dev_null, .dev_zero, .dev_urandom => return @intCast(eff_len),
        .eventfd => {
            if (eff_len < 8) return -LinuxErr.EINVAL;
            const add_val = proc.memReadU64(buf_ptr) orelse return -LinuxErr.EFAULT;
            fdt.lock.lock();
            const s = &fdt.slots[@intCast(fd)];
            s.efd_val +|= add_val;
            if (s.write_fd >= 0 and add_val > 0) {
                const b: [1]u8 = .{1};
                _ = host_c.write(s.write_fd, &b, 1);
            }
            fdt.lock.unlock();
            return 8;
        },
        .host_file_or_pipe, .host_socket => {
            const wfd = if (slot.kind == .host_file_or_pipe and slot.write_fd >= 0) slot.write_fd else slot.host_fd;
            const page_off: usize = @intCast(buf_ptr & vm_mod.PageMask);
            if (offset_opt == null and eff_len <= vm_mod.PageSize - page_off) {
                if (thr.translateReadPage(buf_ptr & ~vm_mod.PageMask)) |hp| {
                    while (true) {
                        if (slot.is_tty and slot.nonblock) {
                            var wpfd = HostPollFd{ .fd = wfd, .events = 0x0004, .revents = 0 };
                            if (host_c.poll(@ptrCast(&wpfd), 1, 0) == 0) return -LinuxErr.EAGAIN;
                        }
                        const n = host_c.write(wfd, hp + page_off, eff_len);
                        if (n >= 0) return @intCast(n);
                        const err = std.c._errno().*;
                        if (err == 4) {
                            if (proc.cancelRequested()) return -LinuxErr.EINTR;
                            continue;
                        }
                        const is_again = if (is_darwin) (err == 35) else (err == 11);
                        if (is_again and !slot.nonblock) {
                            if (proc.cancelRequested()) return -LinuxErr.EINTR;
                            var pfd = HostPollFd{ .fd = wfd, .events = 0x0004, .revents = 0 };
                            _ = host_c.poll(@ptrCast(&pfd), 1, 50);
                            continue;
                        }
                        return darwinErrnoToLinux(err);
                    }
                }
            }
            return sysWriteHostBounce(proc, slot.nonblock, slot.is_tty, wfd, buf_ptr, eff_len, offset_opt);
        },
        else => return -LinuxErr.EBADF,
    }
}

fn sysReadv(proc: *vm_mod.GuestProcess, thr: *vm_mod.GuestThread, fdt: *GuestFdTable, fd: i32, iov_ptr: u64, iovcnt_u: u32, offset_opt: ?i64) i64 {
    const cnt = @min(iovcnt_u, 1024);
    var total: usize = 0;
    var off_cur = offset_opt;
    for (0..cnt) |i| {
        const base = proc.memReadU64(iov_ptr +% i * 16) orelse return -LinuxErr.EFAULT;
        const len = proc.memReadU64(iov_ptr +% i * 16 +% 8) orelse return -LinuxErr.EFAULT;
        if (len == 0) continue;
        const r = sysRead(proc, thr, fdt, fd, base, @intCast(len), off_cur);
        if (r < 0) return if (total > 0) @intCast(total) else r;
        const ur: usize = @intCast(r);
        total += ur;
        if (off_cur) |*o| o.* += r;
        if (ur < len) break;
    }
    return @intCast(total);
}

fn sysWritev(proc: *vm_mod.GuestProcess, thr: *vm_mod.GuestThread, fdt: *GuestFdTable, fd: i32, iov_ptr: u64, iovcnt_u: u32, offset_opt: ?i64) i64 {
    const cnt = @min(iovcnt_u, 1024);
    var total: usize = 0;
    var off_cur = offset_opt;
    for (0..cnt) |i| {
        const base = proc.memReadU64(iov_ptr +% i * 16) orelse return -LinuxErr.EFAULT;
        const len = proc.memReadU64(iov_ptr +% i * 16 +% 8) orelse return -LinuxErr.EFAULT;
        if (len == 0) continue;
        const r = sysWrite(proc, thr, fdt, fd, base, @intCast(len), off_cur);
        if (r < 0) return if (total > 0) @intCast(total) else r;
        const ur: usize = @intCast(r);
        total += ur;
        if (off_cur) |*o| o.* += r;
        if (ur < len) break;
    }
    return @intCast(total);
}

fn ttyLinuxStat(pty_index: u16, is_pty_master: bool) LinuxStatArm64 {
    if (is_pty_master) {
        return .{
            .st_dev = linuxMakeDev(0, 5),
            .st_ino = 2,
            .st_mode = 0o020666,
            .st_nlink = 1,
            .st_rdev = linuxMakeDev(5, 2),
            .st_blksize = 4096,
        };
    }
    return .{
        .st_dev = linuxMakeDev(0, 24),
        .st_ino = @as(u64, pty_index) + 3,
        .st_mode = 0o020620,
        .st_nlink = 1,
        .st_rdev = linuxMakeDev(136, pty_index),
        .st_blksize = 4096,
    };
}

fn sysNewfstatat(proc: *vm_mod.GuestProcess, thr: *vm_mod.GuestThread, dirfd: i32, path_ptr: u64, stat_ptr: u64, flags: u32) i64 {
    const AT_EMPTY_PATH: u32 = 0x1000;
    const AT_SYMLINK_NOFOLLOW: u32 = 0x100;
    var pbuf: [1024]u8 = undefined;
    const raw = proc.memReadCString(path_ptr, &pbuf) orelse "";
    if (raw.len == 0 and (flags & AT_EMPTY_PATH) != 0) {
        return sysFstat(proc, activeFdTable(proc, thr), dirfd, stat_ptr);
    }
    var clean_buf: [1024]u8 = undefined;
    var host_buf: [1024]u8 = undefined;
    const target = resolveVfsTarget(proc, thr, dirfd, raw, &host_buf, &clean_buf) orelse return -LinuxErr.ENOENT;
    const st: LinuxStatArm64 = switch (target) {
        .dev_null, .dev_zero, .dev_urandom => .{ .st_mode = 0o020666, .st_blksize = 4096 },
        .dev_tty => if (!proc.has_tty) return -LinuxErr.ENXIO else ttyLinuxStat(0, false),
        .dev_ptmx => ttyLinuxStat(0, true),
        .dev_pts_n => |pty_n| if (!isPtyActive(pty_n)) return -LinuxErr.ENOENT else ttyLinuxStat(pty_n, false),
        .guest_dup_fd => |gfd| return sysFstat(proc, activeFdTable(proc, thr), @intCast(gfd), stat_ptr),
        .synthetic_bytes => |b| .{ .st_mode = 0o100444, .st_size = @intCast(b.len), .st_nlink = 1 },
        .synthetic_exec => .{ .st_mode = 0o100755, .st_size = 10, .st_nlink = 1, .st_blksize = 4096 },
        .proc_self_maps, .proc_pid_stat, .proc_pid_status, .proc_pid_cmdline => .{ .st_mode = 0o100444, .st_size = 0, .st_nlink = 1 },
        .proc_dir => .{ .st_mode = 0o040555, .st_nlink = 2, .st_blksize = 4096 },
        .proc_self_link => .{
            .st_mode = if ((flags & AT_SYMLINK_NOFOLLOW) != 0) @as(u32, 0o120777) else @as(u32, 0o040555),
            .st_nlink = 1,
            .st_blksize = 4096,
        },
        .proc_self_exe => blk: {
            var eb: [1024]u8 = undefined;
            const ez = bundle.bufPrintZ(&eb, "{s}", .{proc.exeSlice()}) catch return -LinuxErr.ENOENT;
            break :blk fillLinuxStatGeneric(ez.ptr, -1, false, false) orelse LinuxStatArm64{ .st_mode = 0o100755, .st_nlink = 1, .st_size = 4096 };
        },
        .host => |hz| fillLinuxStatGeneric(hz.ptr, -1, (flags & AT_SYMLINK_NOFOLLOW) == 0, false) orelse return currentNegErrno(),
    };
    if (!proc.memWriteBytes(stat_ptr, std.mem.asBytes(&st))) return -LinuxErr.EFAULT;
    return 0;
}

fn sysFstat(proc: *vm_mod.GuestProcess, fdt: *GuestFdTable, fd: i32, stat_ptr: u64) i64 {
    const slot = fdt.getSlotCopy(fd) orelse return -LinuxErr.EBADF;
    const st: LinuxStatArm64 = if (slot.is_tty)
        ttyLinuxStat(slot.pty_index, slot.is_pty_master)
    else switch (slot.kind) {
        .dev_null, .dev_zero, .dev_urandom => .{ .st_mode = 0o020666 },
        .synthetic_mem => .{ .st_mode = 0o100444, .st_size = @intCast(if (slot.mem_bytes) |mb| mb.len else 0), .st_nlink = 1 },
        .host_socket => .{ .st_mode = 0o140777 },
        .host_file_or_pipe => fillLinuxStatGeneric("/dev/null", slot.host_fd, true, true) orelse LinuxStatArm64{ .st_mode = 0o010600 },
        else => .{ .st_mode = 0o010600 },
    };
    if (!proc.memWriteBytes(stat_ptr, std.mem.asBytes(&st))) return -LinuxErr.EFAULT;
    return 0;
}

fn sysStatx(proc: *vm_mod.GuestProcess, thr: *vm_mod.GuestThread, dirfd: i32, path_ptr: u64, flags: u32, statx_ptr: u64) i64 {
    var lstat_buf: LinuxStatArm64 = .{};
    const AT_EMPTY_PATH: u32 = 0x1000;
    const AT_SYMLINK_NOFOLLOW: u32 = 0x100;
    var pbuf: [1024]u8 = undefined;
    const raw = proc.memReadCString(path_ptr, &pbuf) orelse "";
    if (raw.len == 0 and (flags & AT_EMPTY_PATH) != 0) {
        const slot = activeFdTable(proc, thr).getSlotCopy(dirfd) orelse return -LinuxErr.EBADF;
        lstat_buf = if (slot.is_tty)
            ttyLinuxStat(slot.pty_index, slot.is_pty_master)
        else switch (slot.kind) {
            .synthetic_mem => .{ .st_mode = 0o100444, .st_size = @intCast(if (slot.mem_bytes) |mb| mb.len else 0) },
            .host_file_or_pipe => fillLinuxStatGeneric("/dev/null", slot.host_fd, true, true) orelse LinuxStatArm64{ .st_mode = 0o100644 },
            else => .{ .st_mode = 0o010600 },
        };
    } else {
        var clean_buf: [1024]u8 = undefined;
        var host_buf: [1024]u8 = undefined;
        const target = resolveVfsTarget(proc, thr, dirfd, raw, &host_buf, &clean_buf) orelse return -LinuxErr.ENOENT;
        lstat_buf = switch (target) {
            .dev_null, .dev_zero, .dev_urandom => .{ .st_mode = 0o020666 },
            .dev_tty => if (!proc.has_tty) return -LinuxErr.ENXIO else ttyLinuxStat(0, false),
            .dev_ptmx => ttyLinuxStat(0, true),
            .dev_pts_n => |pty_n| if (!isPtyActive(pty_n)) return -LinuxErr.ENOENT else ttyLinuxStat(pty_n, false),
            .guest_dup_fd => |gfd| blk: {
                const slot = activeFdTable(proc, thr).getSlotCopy(@intCast(gfd)) orelse return -LinuxErr.EBADF;
                if (slot.is_tty) break :blk ttyLinuxStat(slot.pty_index, slot.is_pty_master);
                if (slot.kind == .host_file_or_pipe) {
                    break :blk fillLinuxStatGeneric("/dev/null", slot.host_fd, true, true) orelse LinuxStatArm64{ .st_mode = 0o010600 };
                }
                break :blk LinuxStatArm64{ .st_mode = 0o010600 };
            },
            .synthetic_bytes => |b| .{ .st_mode = 0o100444, .st_size = @intCast(b.len) },
            .synthetic_exec => .{ .st_mode = 0o100755, .st_size = 10, .st_nlink = 1, .st_blksize = 4096 },
            .proc_self_maps, .proc_pid_stat, .proc_pid_status, .proc_pid_cmdline => .{ .st_mode = 0o100444, .st_size = 0, .st_nlink = 1 },
            .proc_dir => .{ .st_mode = 0o040555, .st_nlink = 2, .st_blksize = 4096 },
            .proc_self_link => .{
                .st_mode = if ((flags & AT_SYMLINK_NOFOLLOW) != 0) @as(u32, 0o120777) else @as(u32, 0o040555),
                .st_nlink = 1,
                .st_blksize = 4096,
            },
            .proc_self_exe => blk: {
                var eb: [1024]u8 = undefined;
                const ez = bundle.bufPrintZ(&eb, "{s}", .{proc.exeSlice()}) catch return -LinuxErr.ENOENT;
                break :blk fillLinuxStatGeneric(ez.ptr, -1, false, false) orelse LinuxStatArm64{ .st_mode = 0o100755, .st_nlink = 1, .st_size = 4096 };
            },
            .host => |hz| fillLinuxStatGeneric(hz.ptr, -1, (flags & AT_SYMLINK_NOFOLLOW) == 0, false) orelse return currentNegErrno(),
        };
    }
    const sx = statToStatx(lstat_buf);
    if (!proc.memWriteBytes(statx_ptr, std.mem.asBytes(&sx))) return -LinuxErr.EFAULT;
    return 0;
}

fn sysFaccessat(proc: *vm_mod.GuestProcess, thr: *vm_mod.GuestThread, dirfd: i32, path_ptr: u64) i64 {
    var pbuf: [1024]u8 = undefined;
    const raw = proc.memReadCString(path_ptr, &pbuf) orelse return -LinuxErr.EFAULT;
    var clean_buf: [1024]u8 = undefined;
    var host_buf: [1024]u8 = undefined;
    const target = resolveVfsTarget(proc, thr, dirfd, raw, &host_buf, &clean_buf) orelse return -LinuxErr.ENOENT;
    return switch (target) {
        .dev_null, .dev_zero, .dev_urandom, .dev_ptmx, .synthetic_bytes, .synthetic_exec, .proc_self_maps, .proc_self_exe, .proc_self_link, .proc_dir, .proc_pid_stat, .proc_pid_status, .proc_pid_cmdline => 0,
        .dev_tty => if (proc.has_tty) 0 else -LinuxErr.ENXIO,
        .dev_pts_n => |pty_n| if (isPtyActive(pty_n)) 0 else -LinuxErr.ENOENT,
        .guest_dup_fd => |gfd| if (activeFdTable(proc, thr).getSlotCopy(@intCast(gfd)) != null) 0 else -LinuxErr.EBADF,
        .host => |hz| if (fs_util.pathExistsOnDisk(hz.ptr)) 0 else -LinuxErr.ENOENT,
    };
}

fn sysReadlinkat(proc: *vm_mod.GuestProcess, thr: *vm_mod.GuestThread, dirfd: i32, path_ptr: u64, out_ptr: u64, bufsiz: usize) i64 {
    var pbuf: [1024]u8 = undefined;
    const raw = proc.memReadCString(path_ptr, &pbuf) orelse return -LinuxErr.EFAULT;
    var clean_buf: [1024]u8 = undefined;
    var host_buf: [1024]u8 = undefined;
    const target = resolveVfsTarget(proc, thr, dirfd, raw, &host_buf, &clean_buf) orelse return -LinuxErr.ENOENT;
    switch (target) {
        .proc_self_exe => {
            const ex = proc.exeSlice();
            const n = @min(ex.len, bufsiz);
            if (!proc.memWriteBytes(out_ptr, ex[0..n])) return -LinuxErr.EFAULT;
            return @intCast(n);
        },
        .proc_self_link => |pid_v| {
            var pstr_buf: [32]u8 = undefined;
            const pstr = std.fmt.bufPrint(&pstr_buf, "{d}", .{pid_v}) catch return -LinuxErr.EINVAL;
            const n = @min(pstr.len, bufsiz);
            if (!proc.memWriteBytes(out_ptr, pstr[0..n])) return -LinuxErr.EFAULT;
            return @intCast(n);
        },
        .guest_dup_fd => |gfd| {
            var fd_path_buf: [512]u8 = undefined;
            const sp = activeFdTable(proc, thr).getFdPath(@intCast(gfd), &fd_path_buf) orelse return -LinuxErr.ENOENT;
            if (sp.len == 0) return -LinuxErr.ENOENT;
            const n = @min(sp.len, bufsiz);
            if (!proc.memWriteBytes(out_ptr, sp[0..n])) return -LinuxErr.EFAULT;
            return @intCast(n);
        },
        .host => |hz| {
            var rbuf: [1024]u8 = undefined;
            const n = host_c.readlink(hz.ptr, &rbuf, rbuf.len);
            if (n < 0) return currentNegErrno();
            const wn = @min(@as(usize, @intCast(n)), bufsiz);
            if (!proc.memWriteBytes(out_ptr, rbuf[0..wn])) return -LinuxErr.EFAULT;
            return @intCast(wn);
        },
        else => return -LinuxErr.EINVAL,
    }
}

fn sysGetdents64(proc: *vm_mod.GuestProcess, fdt: *GuestFdTable, fd: i32, dirp_ptr: u64, count: usize) i64 {
    if (fd < 0 or fd >= @as(i32, @intCast(MaxGuestFds))) return -LinuxErr.EBADF;
    fdt.lock.lock();
    defer fdt.lock.unlock();
    const slot = &fdt.slots[@intCast(fd)];
    if (slot.kind != .host_file_or_pipe) return -LinuxErr.EBADF;
    if (slot.dir_eof) return 0;

    if (slot.dir_p == null) {
        var pz_buf: [1024]u8 = undefined;
        const pz = bundle.bufPrintZ(&pz_buf, "{s}", .{fdt.paths[@intCast(fd)].slice()}) catch return -LinuxErr.ENOTDIR;
        slot.dir_p = fs_util.opendir(pz.ptr) orelse return -LinuxErr.ENOTDIR;
    }

    var written: usize = 0;
    var scratch: [4096]u8 = undefined;
    const max_w = @min(count, scratch.len);

    while (fs_util.readdir(slot.dir_p.?)) |ent| {
        const ename = fs_util.direntName(ent);
        const rec_len_raw = 19 + ename.len + 1;
        const rec_len: u16 = @intCast((rec_len_raw + 7) & ~@as(usize, 7));
        if (written + rec_len > max_w) {
            if (written == 0) return -LinuxErr.EINVAL;
            break;
        }
        slot.dir_pos +%= 1;
        std.mem.writeInt(u64, scratch[written..][0..8], ent.d_ino, .little);
        std.mem.writeInt(i64, scratch[written + 8 ..][0..8], @intCast(slot.dir_pos), .little);
        std.mem.writeInt(u16, scratch[written + 16 ..][0..2], rec_len, .little);
        scratch[written + 18] = ent.d_type;
        @memset(scratch[written + 19 .. written + rec_len], 0);
        @memcpy(scratch[written + 19 .. written + 19 + ename.len], ename);
        written += rec_len;
    } else {
        slot.dir_eof = true;
    }

    if (written > 0 and !proc.memWriteBytes(dirp_ptr, scratch[0..written])) return -LinuxErr.EFAULT;
    return @intCast(written);
}

fn sysEpollCreate1(fdt: *GuestFdTable, flags: u32) i64 {
    const ep = std.heap.c_allocator.create(EpollState) catch return -LinuxErr.ENOMEM;
    ep.* = .{};
    fdt.lock.lock();
    defer fdt.lock.unlock();
    const gfd = fdt.allocSlotLocked(3) orelse {
        std.heap.c_allocator.destroy(ep);
        return -LinuxErr.EMFILE;
    };
    fdt.slots[@intCast(gfd)] = .{
        .kind = .epoll,
        .cloexec = (flags & 0o2000000) != 0,
        .epoll = ep,
    };
    fdt.epoll_count +|= 1;
    return gfd;
}

fn sysEpollCtl(proc: *vm_mod.GuestProcess, fdt: *GuestFdTable, epfd: i32, op: u32, target_fd: i32, ev_ptr: u64) i64 {
    var ev: LinuxEpollEventArm64 = .{};
    if (op != 2) { // EPOLL_CTL_DEL doesn't require ev
        if (!proc.memReadBytes(ev_ptr, std.mem.asBytes(&ev))) return -LinuxErr.EFAULT;
    }
    if (epfd < 0 or epfd >= @as(i32, @intCast(MaxGuestFds))) return -LinuxErr.EBADF;
    fdt.lock.lock();
    defer fdt.lock.unlock();
    const ep = &fdt.slots[@intCast(epfd)];
    if (ep.kind != .epoll or ep.epoll == null) return -LinuxErr.EINVAL;
    const ep_state = ep.epoll.?;
    const watches = &ep_state.watches;

    switch (op) {
        1 => { // EPOLL_CTL_ADD
            for (watches[0..ep_state.count]) |w| {
                if (w.guest_fd == target_fd) return -LinuxErr.EEXIST;
            }
            if (ep_state.count >= MaxEpollWatches) return -LinuxErr.ENOSPC;
            watches[ep_state.count] = .{ .active = true, .guest_fd = target_fd, .events = ev.events, .data = ev.data };
            ep_state.count += 1;
            return 0;
        },
        2 => { // EPOLL_CTL_DEL
            for (watches[0..ep_state.count], 0..) |w, idx| {
                if (w.guest_fd == target_fd) {
                    ep_state.count -= 1;
                    watches[idx] = watches[ep_state.count];
                    watches[ep_state.count] = .{};
                    return 0;
                }
            }
            return -LinuxErr.ENOENT;
        },
        3 => { // EPOLL_CTL_MOD
            for (watches[0..ep_state.count]) |*w| {
                if (w.guest_fd == target_fd) {
                    w.events = ev.events;
                    w.data = ev.data;
                    return 0;
                }
            }
            return -LinuxErr.ENOENT;
        },
        else => return -LinuxErr.EINVAL,
    }
}

fn linuxEventsToPoll(ev: u32) i16 {
    var p: i16 = 0;
    if ((ev & 0x001) != 0) p |= 0x0001; // EPOLLIN -> POLLIN
    if ((ev & 0x004) != 0) p |= 0x0004; // EPOLLOUT -> POLLOUT
    if ((ev & 0x002) != 0) p |= 0x0002; // EPOLLPRI -> POLLPRI
    return p;
}

fn pollReventsToLinux(rev: i16) u32 {
    var e: u32 = 0;
    if ((rev & 0x0001) != 0) e |= 0x001; // POLLIN -> EPOLLIN
    if ((rev & 0x0004) != 0) e |= 0x004; // POLLOUT -> EPOLLOUT
    if ((rev & 0x0008) != 0) e |= 0x008; // POLLERR -> EPOLLERR
    if ((rev & 0x0010) != 0 or (rev & (if (is_darwin) @as(i16, 0x0010) else @as(i16, 0x2000))) != 0) {
        e |= 0x010 | 0x2000; // POLLHUP -> EPOLLHUP | EPOLLRDHUP
    }
    if ((rev & 0x0020) != 0) e |= 0x008; // POLLNVAL -> EPOLLERR
    return e;
}

fn sysEpollPwait(proc: *vm_mod.GuestProcess, fdt: *GuestFdTable, epfd: i32, events_ptr: u64, maxevents_i: i32, timeout_ms: i32) i64 {
    if (maxevents_i <= 0) return -LinuxErr.EINVAL;
    if (epfd < 0 or epfd >= @as(i32, @intCast(MaxGuestFds))) return -LinuxErr.EBADF;

    const start_ns: i64 = if (timeout_ms > 0) @intCast(profiler.nowNs()) else 0;
    while (true) {
        if (proc.cancelRequested()) return -LinuxErr.EINTR;

        var pfds: [MaxEpollWatches]HostPollFd = undefined;
        var watch_data: [MaxEpollWatches]u64 = undefined;
        var watch_mask: [MaxEpollWatches]u32 = undefined;
        var pre_ready: [MaxEpollWatches]LinuxEpollEventArm64 = undefined;
        var pre_cnt: usize = 0;
        var poll_cnt: usize = 0;

        {
            fdt.lock.lock();
            const ep = &fdt.slots[@intCast(epfd)];
            if (ep.kind != .epoll or ep.epoll == null) {
                fdt.lock.unlock();
                return -LinuxErr.EINVAL;
            }
            const ep_state = ep.epoll.?;
            for (ep_state.watches[0..ep_state.count]) |w| {
                if (!w.active) continue;
                if (w.guest_fd < 0 or w.guest_fd >= @as(i32, @intCast(MaxGuestFds))) continue;
                const ts = fdt.slots[@intCast(w.guest_fd)];
                if (ts.kind == .empty) continue;
                if (ts.kind == .eventfd and ts.efd_val > 0 and (w.events & 0x001) != 0) {
                    pre_ready[pre_cnt] = .{ .events = 0x001, .data = w.data };
                    pre_cnt += 1;
                    continue;
                }
                if (ts.kind == .host_file_or_pipe and ts.write_fd >= 0 and (w.events & 0x004) != 0) {
                    var wpfd = HostPollFd{ .fd = ts.write_fd, .events = 0x0004, .revents = 0 };
                    const wprc = host_c.poll(@ptrCast(&wpfd), 1, 0);
                    if (wprc > 0 and wpfd.revents != 0) {
                        var lev: u32 = pollReventsToLinux(wpfd.revents) & (w.events | 0x018);
                        if (ts.host_fd >= 0 and (w.events & 0x001) != 0) {
                            var rpfd = HostPollFd{ .fd = ts.host_fd, .events = 0x0001, .revents = 0 };
                            if (host_c.poll(@ptrCast(&rpfd), 1, 0) > 0 and rpfd.revents != 0) {
                                lev |= pollReventsToLinux(rpfd.revents) & (w.events | 0x018);
                            }
                        }
                        if (lev != 0 and pre_cnt < pre_ready.len) {
                            pre_ready[pre_cnt] = .{ .events = lev, .data = w.data };
                            pre_cnt += 1;
                            continue;
                        }
                    }
                    if ((w.events & 0x001) == 0 and poll_cnt < pfds.len) {
                        pfds[poll_cnt] = .{ .fd = ts.write_fd, .events = linuxEventsToPoll(w.events), .revents = 0 };
                        watch_data[poll_cnt] = w.data;
                        watch_mask[poll_cnt] = w.events;
                        poll_cnt += 1;
                        continue;
                    }
                }
                if (ts.host_fd >= 0 and poll_cnt < pfds.len) {
                    pfds[poll_cnt] = .{ .fd = ts.host_fd, .events = linuxEventsToPoll(w.events), .revents = 0 };
                    watch_data[poll_cnt] = w.data;
                    watch_mask[poll_cnt] = w.events;
                    poll_cnt += 1;
                }
            }
            fdt.lock.unlock();
        }

        if (pre_cnt > 0) {
            if (poll_cnt > 0) {
                const nprc = host_c.poll(&pfds, poll_cnt, 0);
                if (nprc > 0) {
                    for (0..poll_cnt) |pi| {
                        if (pfds[pi].revents == 0) continue;
                        var lev = pollReventsToLinux(pfds[pi].revents);
                        lev &= (watch_mask[pi] | 0x018);
                        if (lev != 0 and pre_cnt < pre_ready.len) {
                            pre_ready[pre_cnt] = .{ .events = lev, .data = watch_data[pi] };
                            pre_cnt += 1;
                        }
                    }
                }
            }
            const out_n = @min(pre_cnt, @as(usize, @intCast(maxevents_i)));
            if (!proc.memWriteBytes(events_ptr, std.mem.sliceAsBytes(pre_ready[0..out_n]))) return -LinuxErr.EFAULT;
            return @intCast(out_n);
        }

        var slice_ms: i32 = 50;
        if (timeout_ms == 0) {
            slice_ms = 0;
        } else if (timeout_ms > 0) {
            const elapsed_ms: i32 = @intCast(@min(@divTrunc(@as(i64, @intCast(profiler.nowNs())) - start_ns, 1_000_000), std.math.maxInt(i32)));
            const rem_ms = timeout_ms - elapsed_ms;
            if (rem_ms <= 0 and elapsed_ms > 0) return 0;
            slice_ms = @min(50, @max(0, rem_ms));
        }

        if (poll_cnt == 0) {
            if (slice_ms == 0) return 0;
            const hts = std.c.timespec{ .sec = 0, .nsec = @as(c_long, slice_ms) * 1_000_000 };
            _ = host_c.nanosleep(&hts, null);
            if (timeout_ms == 0) return 0;
            continue;
        }

        const prc = host_c.poll(&pfds, poll_cnt, slice_ms);
        if (prc < 0) {
            const err = std.c._errno().*;
            if (err == 4) continue; // EINTR
            return darwinErrnoToLinux(err);
        }
        if (prc > 0) {
            var ready_out: [MaxEpollWatches]LinuxEpollEventArm64 = undefined;
            var r_cnt: usize = 0;
            const limit: usize = @min(@as(usize, @intCast(maxevents_i)), ready_out.len);
            for (0..poll_cnt) |pi| {
                if (pfds[pi].revents == 0) continue;
                var lev = pollReventsToLinux(pfds[pi].revents);
                lev &= (watch_mask[pi] | 0x018); // include requested + ERR/HUP
                if (lev != 0 and r_cnt < limit) {
                    ready_out[r_cnt] = .{ .events = lev, .data = watch_data[pi] };
                    r_cnt += 1;
                }
            }
            if (r_cnt > 0) {
                if (!proc.memWriteBytes(events_ptr, std.mem.sliceAsBytes(ready_out[0..r_cnt]))) return -LinuxErr.EFAULT;
                return @intCast(r_cnt);
            }
        }

        if (timeout_ms == 0) return 0;
        if (timeout_ms > 0) {
            const elapsed_ms = @divTrunc(@as(i64, @intCast(profiler.nowNs())) - start_ns, 1_000_000);
            if (elapsed_ms >= timeout_ms) return 0;
        }
    }
}

fn sysPpoll(proc: *vm_mod.GuestProcess, fdt: *GuestFdTable, fds_ptr: u64, nfds_raw: usize, tmo_ptr: u64) i64 {
    const nfds = @min(nfds_raw, 128);
    const GuestPollFd = extern struct { fd: i32, events: i16, revents: i16 };
    var gpfds: [128]GuestPollFd = undefined;
    if (nfds > 0 and !proc.memReadBytes(fds_ptr, std.mem.sliceAsBytes(gpfds[0..nfds]))) return -LinuxErr.EFAULT;

    var hpfds: [128]HostPollFd = undefined;
    for (0..nfds) |i| {
        const gfd = gpfds[i].fd;
        if (gfd < 0) {
            hpfds[i] = .{ .fd = -1, .events = 0 };
        } else if (fdt.getSlotCopy(gfd)) |slot| {
            const pfd_host = if (slot.kind == .host_file_or_pipe and slot.write_fd >= 0 and (gpfds[i].events & 0x0001) == 0 and (gpfds[i].events & 0x0004) != 0)
                slot.write_fd
            else
                slot.host_fd;
            hpfds[i] = .{ .fd = pfd_host, .events = gpfds[i].events };
        } else {
            hpfds[i] = .{ .fd = -1, .events = 0 };
        }
    }

    var timeout_ms: i32 = -1;
    if (tmo_ptr != 0) {
        var ts: LinuxTimespec = undefined;
        if (proc.memReadBytes(tmo_ptr, std.mem.asBytes(&ts))) {
            const ms128: i128 = @as(i128, ts.tv_sec) * 1000 + @divTrunc(@as(i128, ts.tv_nsec), 1_000_000);
            timeout_ms = @intCast(std.math.clamp(ms128, 0, @as(i128, std.math.maxInt(i32))));
        }
    }
    const start_ms: i64 = @intCast(@divTrunc(profiler.nowNs(), 1_000_000));
    while (true) {
        if (proc.cancelRequested()) return -LinuxErr.EINTR;
        var slice_ms: i32 = 50;
        if (timeout_ms >= 0) {
            const elapsed: i64 = @as(i64, @intCast(@divTrunc(profiler.nowNs(), 1_000_000))) - start_ms;
            const rem = timeout_ms - elapsed;
            if (rem <= 0 and elapsed > 0) return 0;
            slice_ms = @min(50, @max(0, @as(i32, @intCast(rem))));
        }
        const rc = if (nfds > 0) host_c.poll(&hpfds, nfds, slice_ms) else blk: {
            if (slice_ms > 0) {
                const hts = std.c.timespec{ .sec = 0, .nsec = @as(c_long, slice_ms) * 1_000_000 };
                _ = host_c.nanosleep(&hts, null);
            }
            break :blk 0;
        };
        if (rc < 0) {
            const err = std.c._errno().*;
            if (err == 4) continue;
            return darwinErrnoToLinux(err);
        }
        if (rc > 0 or timeout_ms == 0) {
            for (0..nfds) |i| gpfds[i].revents = hpfds[i].revents;
            if (nfds > 0 and !proc.memWriteBytes(fds_ptr, std.mem.sliceAsBytes(gpfds[0..nfds]))) return -LinuxErr.EFAULT;
            return rc;
        }
        if (timeout_ms > 0) {
            const elapsed: i64 = @as(i64, @intCast(@divTrunc(profiler.nowNs(), 1_000_000))) - start_ms;
            if (elapsed >= timeout_ms) return 0;
        }
    }
}

fn writePselectFdSets(
    proc: *vm_mod.GuestProcess,
    nwords: usize,
    rfds_ptr: u64,
    wfds_ptr: u64,
    efds_ptr: u64,
    out_r: []const u64,
    out_w: []const u64,
    out_e: []const u64,
) bool {
    if (nwords == 0) return true;
    if (rfds_ptr != 0 and !proc.memWriteBytes(rfds_ptr, std.mem.sliceAsBytes(out_r[0..nwords]))) return false;
    if (wfds_ptr != 0 and !proc.memWriteBytes(wfds_ptr, std.mem.sliceAsBytes(out_w[0..nwords]))) return false;
    if (efds_ptr != 0 and !proc.memWriteBytes(efds_ptr, std.mem.sliceAsBytes(out_e[0..nwords]))) return false;
    return true;
}

fn sysPselect6(
    proc: *vm_mod.GuestProcess,
    fdt: *GuestFdTable,
    nfds_i: i32,
    rfds_ptr: u64,
    wfds_ptr: u64,
    efds_ptr: u64,
    tmo_ptr: u64,
) i64 {
    if (nfds_i < 0) return -LinuxErr.EINVAL;
    const nfds: usize = @min(@as(usize, @intCast(nfds_i)), MaxGuestFds);
    const nwords: usize = (nfds + 63) / 64;

    var in_r: [MaxGuestFds / 64]u64 = @splat(0);
    var in_w: [MaxGuestFds / 64]u64 = @splat(0);
    var in_e: [MaxGuestFds / 64]u64 = @splat(0);
    if (nwords > 0) {
        if (rfds_ptr != 0 and !proc.memReadBytes(rfds_ptr, std.mem.sliceAsBytes(in_r[0..nwords]))) return -LinuxErr.EFAULT;
        if (wfds_ptr != 0 and !proc.memReadBytes(wfds_ptr, std.mem.sliceAsBytes(in_w[0..nwords]))) return -LinuxErr.EFAULT;
        if (efds_ptr != 0 and !proc.memReadBytes(efds_ptr, std.mem.sliceAsBytes(in_e[0..nwords]))) return -LinuxErr.EFAULT;
    }

    var timeout_ms: i32 = -1;
    if (tmo_ptr != 0) {
        var ts: LinuxTimespec = undefined;
        if (!proc.memReadBytes(tmo_ptr, std.mem.asBytes(&ts))) return -LinuxErr.EFAULT;
        if (ts.tv_sec < 0 or ts.tv_nsec < 0 or ts.tv_nsec >= 1_000_000_000) return -LinuxErr.EINVAL;
        const ms128: i128 = @as(i128, ts.tv_sec) * 1000 + @divTrunc(@as(i128, ts.tv_nsec), 1_000_000);
        timeout_ms = @intCast(std.math.clamp(ms128, 0, @as(i128, std.math.maxInt(i32))));
    }

    var out_r: [MaxGuestFds / 64]u64 = @splat(0);
    var out_w: [MaxGuestFds / 64]u64 = @splat(0);
    var out_e: [MaxGuestFds / 64]u64 = @splat(0);

    const SelWatch = struct {
        gfd: usize = 0,
        watch_r: bool = false,
        watch_w: bool = false,
        watch_e: bool = false,
        r_idx: u16 = 0xFFFF,
        w_idx: u16 = 0xFFFF,
    };
    var watches: [MaxGuestFds]SelWatch = undefined;
    var w_cnt: usize = 0;
    var hpfds: [MaxGuestFds * 2]HostPollFd = undefined;
    var p_cnt: usize = 0;
    var pre_ready: bool = false;

    for (0..nfds) |gfd| {
        const w = gfd >> 6;
        const bit: u64 = @as(u64, 1) << @intCast(gfd & 63);
        const wr = (in_r[w] & bit) != 0;
        const ww = (in_w[w] & bit) != 0;
        const we = (in_e[w] & bit) != 0;
        if (!wr and !ww and !we) continue;

        const slot = fdt.getSlotCopy(@intCast(gfd)) orelse return -LinuxErr.EBADF;
        switch (slot.kind) {
            .dev_null, .dev_zero, .dev_urandom, .synthetic_mem => {
                if (wr) out_r[w] |= bit;
                if (ww) out_w[w] |= bit;
                if (wr or ww) pre_ready = true;
            },
            .eventfd => {
                if (ww) {
                    out_w[w] |= bit;
                    pre_ready = true;
                }
                if (wr) {
                    if (slot.efd_val > 0) {
                        out_r[w] |= bit;
                        pre_ready = true;
                    } else if (slot.host_fd >= 0) {
                        const r_i: u16 = @intCast(p_cnt);
                        hpfds[p_cnt] = .{ .fd = slot.host_fd, .events = 0x0001 };
                        p_cnt += 1;
                        watches[w_cnt] = .{ .gfd = gfd, .watch_r = true, .r_idx = r_i };
                        w_cnt += 1;
                    }
                }
            },
            .host_file_or_pipe, .host_socket => {
                var sw = SelWatch{ .gfd = gfd, .watch_r = wr, .watch_w = ww, .watch_e = we };
                if (slot.kind == .host_file_or_pipe and slot.write_fd >= 0) {
                    if ((wr or we) and slot.host_fd >= 0) {
                        sw.r_idx = @intCast(p_cnt);
                        hpfds[p_cnt] = .{
                            .fd = slot.host_fd,
                            .events = (if (wr) @as(i16, 0x0001) else 0) | (if (we) @as(i16, 0x0002) else 0),
                        };
                        p_cnt += 1;
                    }
                    if (ww) {
                        sw.w_idx = @intCast(p_cnt);
                        hpfds[p_cnt] = .{ .fd = slot.write_fd, .events = 0x0004 };
                        p_cnt += 1;
                    }
                } else if (slot.host_fd >= 0) {
                    const ev: i16 = (if (wr) @as(i16, 0x0001) else 0) |
                        (if (ww) @as(i16, 0x0004) else 0) |
                        (if (we) @as(i16, 0x0002) else 0);
                    const idx: u16 = @intCast(p_cnt);
                    hpfds[p_cnt] = .{ .fd = slot.host_fd, .events = ev };
                    p_cnt += 1;
                    if (wr or we) sw.r_idx = idx;
                    if (ww) sw.w_idx = idx;
                }
                if (sw.r_idx != 0xFFFF or sw.w_idx != 0xFFFF) {
                    watches[w_cnt] = sw;
                    w_cnt += 1;
                }
            },
            else => return -LinuxErr.EBADF,
        }
    }

    const start_ms: i64 = @intCast(@divTrunc(profiler.nowNs(), 1_000_000));
    while (true) {
        if (proc.cancelRequested()) return -LinuxErr.EINTR;

        var slice_ms: i32 = if (pre_ready) 0 else 50;
        if (!pre_ready) {
            if (timeout_ms == 0) {
                slice_ms = 0;
            } else if (timeout_ms > 0) {
                const elapsed: i64 = @as(i64, @intCast(@divTrunc(profiler.nowNs(), 1_000_000))) - start_ms;
                const rem = timeout_ms - elapsed;
                if (rem <= 0 and elapsed > 0) {
                    if (!writePselectFdSets(proc, nwords, rfds_ptr, wfds_ptr, efds_ptr, &out_r, &out_w, &out_e)) {
                        return -LinuxErr.EFAULT;
                    }
                    return 0;
                }
                slice_ms = @min(50, @max(0, @as(i32, @intCast(rem))));
            }
        }

        const rc: c_int = if (p_cnt > 0) host_c.poll(&hpfds, p_cnt, slice_ms) else blk: {
            if (slice_ms > 0) {
                const hts = std.c.timespec{ .sec = 0, .nsec = @as(c_long, slice_ms) * 1_000_000 };
                _ = host_c.nanosleep(&hts, null);
            }
            break :blk 0;
        };
        if (rc < 0 and !pre_ready) {
            const err = std.c._errno().*;
            if (err == 4) continue;
            return darwinErrnoToLinux(err);
        }

        if (pre_ready or rc > 0) {
            for (watches[0..w_cnt]) |sw| {
                const w = sw.gfd >> 6;
                const bit: u64 = @as(u64, 1) << @intCast(sw.gfd & 63);
                if (sw.r_idx != 0xFFFF) {
                    const rev = hpfds[sw.r_idx].revents;
                    if (sw.watch_r and (rev & 0x0019) != 0) out_r[w] |= bit; // POLLIN | POLLERR | POLLHUP
                    if (sw.watch_e and (rev & 0x0002) != 0) out_e[w] |= bit; // POLLPRI
                }
                if (sw.w_idx != 0xFFFF) {
                    const wrev = hpfds[sw.w_idx].revents;
                    if (sw.watch_w and (wrev & 0x000C) != 0) out_w[w] |= bit; // POLLOUT | POLLERR
                }
            }
            var total_bits: i64 = 0;
            for (0..nwords) |wi| {
                total_bits += @as(i64, @popCount(out_r[wi])) + @as(i64, @popCount(out_w[wi])) + @as(i64, @popCount(out_e[wi]));
            }
            if (total_bits > 0) {
                if (!writePselectFdSets(proc, nwords, rfds_ptr, wfds_ptr, efds_ptr, &out_r, &out_w, &out_e)) {
                    return -LinuxErr.EFAULT;
                }
                return total_bits;
            }
        }

        if (timeout_ms == 0) {
            if (!writePselectFdSets(proc, nwords, rfds_ptr, wfds_ptr, efds_ptr, &out_r, &out_w, &out_e)) {
                return -LinuxErr.EFAULT;
            }
            return 0;
        }
        if (timeout_ms > 0) {
            const elapsed: i64 = @as(i64, @intCast(@divTrunc(profiler.nowNs(), 1_000_000))) - start_ms;
            if (elapsed >= timeout_ms) {
                if (!writePselectFdSets(proc, nwords, rfds_ptr, wfds_ptr, efds_ptr, &out_r, &out_w, &out_e)) {
                    return -LinuxErr.EFAULT;
                }
                return 0;
            }
        }
    }
}

fn sysSocket(fdt: *GuestFdTable, domain_u: u32, type_u: u32, proto_u: u32) i64 {
    if (comptime is_darwin) {
        if (domain_u != 1 and domain_u != 2 and domain_u != 10) return -LinuxErr.EAFNOSUPPORT;
    }
    const SOCK_NONBLOCK: u32 = 0o4000;
    const SOCK_CLOEXEC: u32 = 0o2000000;
    const hdom = guestFamilyToHost(@truncate(domain_u));
    const base_type: c_int = @intCast(type_u & 0xFF);
    const nonblock = (type_u & SOCK_NONBLOCK) != 0;
    const cloexec = (type_u & SOCK_CLOEXEC) != 0;

    const sfd = host_c.socket(hdom, base_type, @bitCast(proto_u));
    if (sfd < 0) return currentNegErrno();

    if (comptime is_darwin) {
        const one: c_int = 1;
        _ = host_c.setsockopt(sfd, 0xffff, 0x1022, &one, @sizeOf(c_int)); // SO_NOSIGPIPE
    }
    if (nonblock) {
        const fl = host_c.fcntl(sfd, 3, @as(c_int, 0));
        if (fl >= 0) _ = host_c.fcntl(sfd, 4, fl | @as(c_int, 0x0004));
    }

    fdt.lock.lock();
    defer fdt.lock.unlock();
    const gfd = fdt.allocSlotLocked(3) orelse {
        _ = host_c.close(sfd);
        return -LinuxErr.EMFILE;
    };
    fdt.slots[@intCast(gfd)] = .{
        .kind = .host_socket,
        .host_fd = sfd,
        .host_owned = true,
        .cloexec = cloexec,
        .nonblock = nonblock,
        .sock_domain = hdom,
        .sock_type = base_type,
    };
    return gfd;
}

fn sysSocketPair(proc: *vm_mod.GuestProcess, fdt: *GuestFdTable, domain_u: u32, type_u: u32, proto_u: u32, sv_ptr: u64) i64 {
    const hdom = guestFamilyToHost(@truncate(domain_u));
    const base_type: c_int = @intCast(type_u & 0xFF);
    var hsv: [2]c_int = undefined;
    if (host_c.socketpair(hdom, base_type, @bitCast(proto_u), &hsv) != 0) return currentNegErrno();

    const nonblock = (type_u & 0o4000) != 0;
    const cloexec = (type_u & 0o2000000) != 0;
    for (hsv) |h| {
        if (comptime is_darwin) {
            const one: c_int = 1;
            _ = host_c.setsockopt(h, 0xffff, 0x1022, &one, @sizeOf(c_int)); // SO_NOSIGPIPE
        }
        if (nonblock) {
            const fl = host_c.fcntl(h, 3, @as(c_int, 0));
            if (fl >= 0) _ = host_c.fcntl(h, 4, fl | @as(c_int, 0x0004));
        }
    }

    fdt.lock.lock();
    defer fdt.lock.unlock();
    const g0 = fdt.allocSlotLocked(3) orelse {
        _ = host_c.close(hsv[0]);
        _ = host_c.close(hsv[1]);
        return -LinuxErr.EMFILE;
    };
    fdt.slots[@intCast(g0)] = .{
        .kind = .host_socket,
        .host_fd = hsv[0],
        .host_owned = true,
        .cloexec = cloexec,
        .nonblock = nonblock,
        .sock_domain = hdom,
        .sock_type = base_type,
    };
    const g1 = fdt.allocSlotLocked(3) orelse {
        GuestFdTable.closeEntry(&fdt.slots[@intCast(g0)]);
        _ = host_c.close(hsv[1]);
        return -LinuxErr.EMFILE;
    };
    fdt.slots[@intCast(g1)] = .{
        .kind = .host_socket,
        .host_fd = hsv[1],
        .host_owned = true,
        .cloexec = cloexec,
        .nonblock = nonblock,
        .sock_domain = hdom,
        .sock_type = base_type,
    };
    const out = [2]i32{ g0, g1 };
    if (!proc.memWriteBytes(sv_ptr, std.mem.asBytes(&out))) {
        GuestFdTable.closeEntry(&fdt.slots[@intCast(g0)]);
        GuestFdTable.closeEntry(&fdt.slots[@intCast(g1)]);
        return -LinuxErr.EFAULT;
    }
    return 0;
}

const SockAddrCall = enum { bind, connect };

fn sysSocketAddrCall(
    proc: *vm_mod.GuestProcess,
    thr: *vm_mod.GuestThread,
    fdt: *GuestFdTable,
    fd: i32,
    addr_ptr: u64,
    addr_len: u32,
    kind: SockAddrCall,
) i64 {
    const slot = fdt.getSlotCopy(fd) orelse return -LinuxErr.EBADF;
    if (slot.kind != .host_socket) return -LinuxErr.ENOTSOCK;
    var prep: PreparedSockAddr = .{};
    const prep_rc = prepareHostSockAddr(proc, thr, addr_ptr, addr_len, &prep);
    if (prep_rc < 0) return prep_rc;
    const guard = enterSockChdir(&prep);
    if (guard.err_rc < 0) return guard.err_rc;
    const rc = if (kind == .bind)
        host_c.bind(slot.host_fd, &prep.hbuf, prep.hlen)
    else
        host_c.connect(slot.host_fd, &prep.hbuf, prep.hlen);
    const herr: c_int = if (rc != 0) std.c._errno().* else 0;
    leaveSockChdir(guard);
    return if (rc != 0) darwinErrnoToLinux(herr) else 0;
}

fn sysAccept4(proc: *vm_mod.GuestProcess, fdt: *GuestFdTable, fd: i32, addr_ptr: u64, len_ptr: u64, flags: u32) i64 {
    const slot = fdt.getSlotCopy(fd) orelse return -LinuxErr.EBADF;
    if (slot.kind != .host_socket) return -LinuxErr.ENOTSOCK;
    var hbuf: [256]u8 = @splat(0);
    var hlen: u32 = 256;
    var cfd: c_int = -1;
    while (true) {
        if (waitFdReadableOrCancel(proc, slot.host_fd, slot.nonblock)) |err_rc| return err_rc;
        hlen = 256;
        cfd = host_c.accept(slot.host_fd, if (addr_ptr != 0) &hbuf else null, if (len_ptr != 0) &hlen else null);
        if (cfd < 0) {
            const err = std.c._errno().*;
            const is_again = if (is_darwin) (err == 35) else (err == 11);
            if ((is_again or err == 4) and !slot.nonblock) continue;
            return darwinErrnoToLinux(err);
        }
        break;
    }

    const nonblock = (flags & 0o4000) != 0;
    const cloexec = (flags & 0o2000000) != 0;
    if (comptime is_darwin) {
        const one: c_int = 1;
        _ = host_c.setsockopt(cfd, 0xffff, 0x1022, &one, @sizeOf(c_int));
    }
    if (nonblock) {
        const fl = host_c.fcntl(cfd, 3, @as(c_int, 0));
        if (fl >= 0) _ = host_c.fcntl(cfd, 4, fl | @as(c_int, 0x0004));
    }
    if (addr_ptr != 0 and len_ptr != 0) {
        _ = hostSockAddrToGuest(proc, hbuf[0..hlen], addr_ptr, len_ptr);
    }

    fdt.lock.lock();
    defer fdt.lock.unlock();
    const gfd = fdt.allocSlotLocked(3) orelse {
        _ = host_c.close(cfd);
        return -LinuxErr.EMFILE;
    };
    fdt.slots[@intCast(gfd)] = .{
        .kind = .host_socket,
        .host_fd = cfd,
        .host_owned = true,
        .cloexec = cloexec,
        .nonblock = nonblock,
        .sock_domain = slot.sock_domain,
        .sock_type = slot.sock_type,
    };
    return gfd;
}

fn linuxMsgFlagsToHost(lflags: u32) c_int {
    if (is_linux) return @bitCast(lflags);
    var hf: c_int = 0;
    if ((lflags & 0x2) != 0) hf |= 0x2; // MSG_PEEK
    if ((lflags & 0x40) != 0) hf |= 0x80; // MSG_DONTWAIT
    return hf;
}

fn sysSendto(
    proc: *vm_mod.GuestProcess,
    thr: *vm_mod.GuestThread,
    fdt: *GuestFdTable,
    fd: i32,
    buf_ptr: u64,
    len: usize,
    flags: u32,
    addr_ptr: u64,
    addr_len: u32,
) i64 {
    const slot = fdt.getSlotCopy(fd) orelse return -LinuxErr.EBADF;
    if (slot.kind != .host_socket) return sysWrite(proc, thr, fdt, fd, buf_ptr, len, null);

    var tmp: [32768]u8 = undefined;
    const chunk = @min(len, tmp.len);
    if (chunk > 0 and !proc.memReadBytes(buf_ptr, tmp[0..chunk])) return -LinuxErr.EFAULT;

    var prep: PreparedSockAddr = .{};
    const has_addr = (addr_ptr != 0 and addr_len > 0);
    if (has_addr) {
        const prep_rc = prepareHostSockAddr(proc, thr, addr_ptr, addr_len, &prep);
        if (prep_rc < 0) return prep_rc;
    }
    const guard = if (has_addr) enterSockChdir(&prep) else SockChdirGuard{};
    if (guard.err_rc < 0) return guard.err_rc;
    const r = host_c.sendto(
        slot.host_fd,
        &tmp,
        chunk,
        linuxMsgFlagsToHost(flags),
        if (has_addr) &prep.hbuf else null,
        prep.hlen,
    );
    const herr: c_int = if (r < 0) std.c._errno().* else 0;
    leaveSockChdir(guard);
    return if (r < 0) darwinErrnoToLinux(herr) else r;
}

fn sysRecvfrom(proc: *vm_mod.GuestProcess, thr: *vm_mod.GuestThread, fdt: *GuestFdTable, fd: i32, buf_ptr: u64, len: usize, flags: u32, addr_ptr: u64, len_ptr: u64) i64 {
    const slot = fdt.getSlotCopy(fd) orelse return -LinuxErr.EBADF;
    if (slot.kind != .host_socket) return sysRead(proc, thr, fdt, fd, buf_ptr, len, null);

    var tmp: [32768]u8 = undefined;
    const chunk = @min(len, tmp.len);
    var haddr: [256]u8 = @splat(0);
    var hlen: u32 = 256;
    const has_addr = (addr_ptr != 0 and len_ptr != 0);
    const eff_nb = slot.nonblock or (flags & 0x40) != 0;
    while (true) {
        if (waitFdReadableOrCancel(proc, slot.host_fd, eff_nb)) |err_rc| return err_rc;
        hlen = 256;
        const r = host_c.recvfrom(slot.host_fd, &tmp, chunk, linuxMsgFlagsToHost(flags), if (has_addr) &haddr else null, if (has_addr) &hlen else null);
        if (r < 0) {
            const err = std.c._errno().*;
            const is_again = if (is_darwin) (err == 35) else (err == 11);
            if ((is_again or err == 4) and !eff_nb) continue;
            return darwinErrnoToLinux(err);
        }
        const un: usize = @intCast(r);
        if (un > 0 and !proc.memWriteBytes(buf_ptr, tmp[0..un])) return -LinuxErr.EFAULT;
        if (has_addr) _ = hostSockAddrToGuest(proc, haddr[0..hlen], addr_ptr, len_ptr);
        return @intCast(un);
    }
}

fn hostMsgFlagsToLinux(hflags: c_int) i32 {
    if (comptime is_linux) return @intCast(hflags);
    var lf: i32 = 0;
    if ((hflags & 0x1) != 0) lf |= 0x1; // MSG_OOB
    if ((hflags & 0x2) != 0) lf |= 0x2; // MSG_PEEK
    if ((hflags & 0x8) != 0) lf |= 0x80; // MSG_EOR
    if ((hflags & 0x10) != 0) lf |= 0x20; // MSG_TRUNC
    if ((hflags & 0x20) != 0) lf |= 0x08; // MSG_CTRUNC
    return lf;
}

fn cmsgAlign(val: usize, align_sz: usize) usize {
    return (val + align_sz - 1) & ~(align_sz - 1);
}

fn sysSendRecvMsg(
    proc: *vm_mod.GuestProcess,
    thr: *vm_mod.GuestThread,
    fdt: *GuestFdTable,
    is_send: bool,
    fd: i32,
    msghdr_ptr: u64,
    flags: u32,
) i64 {
    const slot = fdt.getSlotCopy(fd) orelse return -LinuxErr.EBADF;

    // struct msghdr (64-bit Linux): name(0..8), namelen(8..12), iov(16..24), iovlen(24..32), control(32..40), controllen(40..48), flags(48..52)
    var hdr: [56]u8 = undefined;
    if (!proc.memReadBytes(msghdr_ptr, &hdr)) return -LinuxErr.EFAULT;
    const name_ptr = std.mem.readInt(u64, hdr[0..8], .little);
    const namelen = std.mem.readInt(u32, hdr[8..12], .little);
    const iov_ptr = std.mem.readInt(u64, hdr[16..24], .little);
    const iovlen_raw = std.mem.readInt(u64, hdr[24..32], .little);
    const ctrl_ptr = std.mem.readInt(u64, hdr[32..40], .little);
    const ctrllen_raw = std.mem.readInt(u64, hdr[40..48], .little);

    const iov_cnt: usize = @intCast(@min(iovlen_raw, 64));
    if (slot.kind != .host_socket) {
        return if (is_send)
            sysWritev(proc, thr, fdt, fd, iov_ptr, @truncate(iov_cnt), null)
        else
            sysReadv(proc, thr, fdt, fd, iov_ptr, @truncate(iov_cnt), null);
    }

    var iov_bases: [64]u64 = undefined;
    var iov_lens: [64]usize = undefined;
    var total_len: usize = 0;
    const max_msg_bytes: usize = 16 * 1024 * 1024;
    for (0..iov_cnt) |i| {
        const base = proc.memReadU64(iov_ptr +% i * 16) orelse return -LinuxErr.EFAULT;
        const raw_len = proc.memReadU64(iov_ptr +% i * 16 +% 8) orelse return -LinuxErr.EFAULT;
        iov_bases[i] = base;
        const clamped_len: usize = @intCast(@min(raw_len, max_msg_bytes - total_len));
        if (is_send and raw_len > max_msg_bytes - total_len) return -LinuxErr.EMSGSIZE;
        iov_lens[i] = clamped_len;
        total_len += clamped_len;
    }

    var stack_payload: [32768]u8 = undefined;
    var heap_payload: ?[]u8 = null;
    defer if (heap_payload) |hp| std.heap.c_allocator.free(hp);
    const payload: []u8 = if (total_len <= stack_payload.len)
        stack_payload[0..total_len]
    else blk: {
        const hp = std.heap.c_allocator.alloc(u8, total_len) catch return -LinuxErr.ENOMEM;
        heap_payload = hp;
        break :blk hp;
    };

    const eff_nb = slot.nonblock or (flags & 0x40) != 0;
    const hflags = linuxMsgFlagsToHost(flags);

    if (is_send) {
        if (total_len == 0 and ctrllen_raw == 0) return 0;

        var g_off: usize = 0;
        for (0..iov_cnt) |i| {
            const l = iov_lens[i];
            if (l > 0) {
                if (!proc.memReadBytes(iov_bases[i], payload[g_off .. g_off + l])) return -LinuxErr.EFAULT;
                g_off += l;
            }
        }

        var tmp_null_fds: [32]c_int = @splat(-1);
        var tmp_null_cnt: usize = 0;
        defer {
            for (tmp_null_fds[0..tmp_null_cnt]) |nf| {
                if (nf >= 0) _ = host_c.close(nf);
            }
        }

        var hctrl_buf: [1024]u8 = @splat(0);
        var hctrl_len: usize = 0;
        if (ctrl_ptr != 0 and ctrllen_raw > 0) {
            const gctrl_len: usize = @intCast(@min(ctrllen_raw, 1024));
            var gctrl_buf: [1024]u8 = undefined;
            if (!proc.memReadBytes(ctrl_ptr, gctrl_buf[0..gctrl_len])) return -LinuxErr.EFAULT;

            const host_hdr_sz: usize = if (comptime is_darwin) 12 else 16;
            const host_align: usize = if (comptime is_darwin) 4 else 8;
            const host_sol_socket: i32 = if (comptime is_darwin) 0xffff else 1;

            var pos: usize = 0;
            while (pos + 16 <= gctrl_len) {
                const gc_len64 = std.mem.readInt(u64, gctrl_buf[pos..][0..8], .little);
                const gc_level = std.mem.readInt(i32, gctrl_buf[pos + 8 ..][0..4], .little);
                const gc_type = std.mem.readInt(i32, gctrl_buf[pos + 12 ..][0..4], .little);
                if (gc_len64 < 16 or pos + gc_len64 > gctrl_len) break;
                const gc_len: usize = @intCast(gc_len64);

                if (gc_level == 1 and gc_type == 1) { // SOL_SOCKET, SCM_RIGHTS
                    const nfds = @min((gc_len - 16) / 4, 64);
                    if (nfds > 0) {
                        var hfds: [64]c_int = undefined;
                        for (0..nfds) |fi| {
                            const gfd = std.mem.readInt(i32, gctrl_buf[pos + 16 + fi * 4 ..][0..4], .little);
                            const fslot = fdt.getSlotCopy(gfd) orelse return -LinuxErr.EBADF;
                            switch (fslot.kind) {
                                .host_file_or_pipe, .host_socket => {
                                    hfds[fi] = if (fslot.host_fd >= 0) fslot.host_fd else if (fslot.write_fd >= 0) fslot.write_fd else return -LinuxErr.EBADF;
                                },
                                .dev_null, .dev_zero => {
                                    const dpath: [*:0]const u8 = if (fslot.kind == .dev_null) "/dev/null" else "/dev/zero";
                                    const dfd = host_c.open(dpath, if (fslot.kind == .dev_null) @as(c_int, 2) else @as(c_int, 0));
                                    if (dfd < 0) return currentNegErrno();
                                    if (tmp_null_cnt >= tmp_null_fds.len) {
                                        _ = host_c.close(dfd);
                                        return -LinuxErr.EMFILE;
                                    }
                                    tmp_null_fds[tmp_null_cnt] = dfd;
                                    tmp_null_cnt += 1;
                                    hfds[fi] = dfd;
                                },
                                else => return -LinuxErr.EBADF,
                            }
                        }
                        const needed = host_hdr_sz + nfds * 4;
                        if (hctrl_len + needed > hctrl_buf.len) return -LinuxErr.ENOMEM;
                        if (comptime is_darwin) {
                            std.mem.writeInt(u32, hctrl_buf[hctrl_len..][0..4], @intCast(needed), .little);
                            std.mem.writeInt(i32, hctrl_buf[hctrl_len + 4 ..][0..4], host_sol_socket, .little);
                            std.mem.writeInt(i32, hctrl_buf[hctrl_len + 8 ..][0..4], 1, .little);
                        } else {
                            std.mem.writeInt(u64, hctrl_buf[hctrl_len..][0..8], needed, .little);
                            std.mem.writeInt(i32, hctrl_buf[hctrl_len + 8 ..][0..4], host_sol_socket, .little);
                            std.mem.writeInt(i32, hctrl_buf[hctrl_len + 12 ..][0..4], 1, .little);
                        }
                        for (0..nfds) |fi| {
                            std.mem.writeInt(i32, hctrl_buf[hctrl_len + host_hdr_sz + fi * 4 ..][0..4], hfds[fi], .little);
                        }
                        hctrl_len += cmsgAlign(needed, host_align);
                    }
                }
                const step = cmsgAlign(gc_len, 8);
                if (pos + step > gctrl_len or step == 0) break;
                pos += step;
            }
        }

        var prep: PreparedSockAddr = .{};
        const has_addr = (name_ptr != 0 and namelen > 0);
        if (has_addr) {
            const prep_rc = prepareHostSockAddr(proc, thr, name_ptr, namelen, &prep);
            if (prep_rc < 0) return prep_rc;
        }
        const guard = if (has_addr) enterSockChdir(&prep) else SockChdirGuard{};
        if (guard.err_rc < 0) return guard.err_rc;
        defer leaveSockChdir(guard);

        var hiov = HostIovec{
            .iov_base = if (payload.len > 0) @ptrCast(payload.ptr) else null,
            .iov_len = payload.len,
        };
        const hmsg = HostMsgHdr{
            .msg_name = if (has_addr) @ptrCast(&prep.hbuf) else null,
            .msg_namelen = if (has_addr) prep.hlen else 0,
            .msg_iov = if (payload.len > 0) @ptrCast(&hiov) else null,
            .msg_iovlen = if (payload.len > 0) 1 else 0,
            .msg_control = if (hctrl_len > 0) @ptrCast(&hctrl_buf) else null,
            .msg_controllen = @intCast(hctrl_len),
        };

        while (true) {
            const r = host_c.sendmsg(slot.host_fd, &hmsg, hflags);
            if (r >= 0) return r;
            const err = std.c._errno().*;
            const is_again = if (is_darwin) (err == 35) else (err == 11);
            if ((is_again or err == 4) and !eff_nb) {
                if (proc.cancelRequested()) return -LinuxErr.EINTR;
                var pfd = HostPollFd{ .fd = slot.host_fd, .events = 0x0004, .revents = 0 };
                _ = host_c.poll(@ptrCast(&pfd), 1, 50);
                continue;
            }
            return darwinErrnoToLinux(err);
        }
    } else {
        const cmsg_cloexec = (flags & 0x4000_0000) != 0;
        var haddr: [256]u8 = @splat(0);
        var hctrl: [1024]u8 = @splat(0);
        const want_ctrl = (ctrl_ptr != 0 and ctrllen_raw > 0);
        var hiov = HostIovec{
            .iov_base = if (payload.len > 0) @ptrCast(payload.ptr) else null,
            .iov_len = payload.len,
        };
        var hmsg: HostMsgHdr = undefined;
        var recvd: isize = 0;

        while (true) {
            if (waitFdReadableOrCancel(proc, slot.host_fd, eff_nb)) |err_rc| return err_rc;
            hmsg = .{
                .msg_name = if (name_ptr != 0 and namelen > 0) @ptrCast(&haddr) else null,
                .msg_namelen = if (name_ptr != 0 and namelen > 0) @min(namelen, @as(u32, haddr.len)) else 0,
                .msg_iov = if (payload.len > 0) @ptrCast(&hiov) else null,
                .msg_iovlen = if (payload.len > 0) 1 else 0,
                .msg_control = if (want_ctrl) @ptrCast(&hctrl) else null,
                .msg_controllen = if (want_ctrl) @intCast(hctrl.len) else 0,
            };
            const r = host_c.recvmsg(slot.host_fd, &hmsg, hflags);
            if (r < 0) {
                const err = std.c._errno().*;
                const is_again = if (is_darwin) (err == 35) else (err == 11);
                if ((is_again or err == 4) and !eff_nb) continue;
                return darwinErrnoToLinux(err);
            }
            recvd = r;
            break;
        }

        const un: usize = @intCast(recvd);
        var w_off: usize = 0;
        for (0..iov_cnt) |i| {
            if (w_off >= un) break;
            const take = @min(iov_lens[i], un - w_off);
            if (take > 0) {
                if (!proc.memWriteBytesWritable(iov_bases[i], payload[w_off .. w_off + take])) return -LinuxErr.EFAULT;
                w_off += take;
            }
        }

        if (name_ptr != 0 and namelen > 0) {
            if (hmsg.msg_namelen > 0) {
                _ = hostSockAddrToGuest(proc, haddr[0..hmsg.msg_namelen], name_ptr, msghdr_ptr +% 8);
            } else {
                _ = proc.memWriteU32(msghdr_ptr +% 8, 0);
            }
        }

        var out_lflags: i32 = hostMsgFlagsToLinux(hmsg.msg_flags);
        var out_ctrllen: u64 = 0;
        if (want_ctrl and hmsg.msg_controllen > 0) {
            var gctrl_buf: [1024]u8 = @splat(0);
            const gctrl_cap: usize = @intCast(@min(ctrllen_raw, gctrl_buf.len));
            const hctrl_len: usize = @min(@as(usize, @intCast(hmsg.msg_controllen)), hctrl.len);
            const host_hdr_sz: usize = if (comptime is_darwin) 12 else 16;
            const host_align: usize = if (comptime is_darwin) 4 else 8;
            const host_sol_socket: i32 = if (comptime is_darwin) 0xffff else 1;
            const sock_sol_level: c_int = if (comptime is_darwin) 0xffff else 1;
            const sock_so_type: c_int = if (comptime is_darwin) 0x1008 else 3;

            var hpos: usize = 0;
            var gpos: usize = 0;
            while (hpos + host_hdr_sz <= hctrl_len) {
                const hc_len: usize = if (comptime is_darwin)
                    @intCast(std.mem.readInt(u32, hctrl[hpos..][0..4], .little))
                else
                    @intCast(@min(std.mem.readInt(u64, hctrl[hpos..][0..8], .little), hctrl_len));
                const hc_level = std.mem.readInt(i32, hctrl[hpos + (host_hdr_sz - 8) ..][0..4], .little);
                const hc_type = std.mem.readInt(i32, hctrl[hpos + (host_hdr_sz - 4) ..][0..4], .little);
                if (hc_len < host_hdr_sz or hpos + hc_len > hctrl_len) break;

                if (hc_level == host_sol_socket and hc_type == 1) { // SCM_RIGHTS
                    const nfds = (hc_len - host_hdr_sz) / 4;
                    var placed_gfds: [64]i32 = undefined;
                    var placed_cnt: usize = 0;
                    const max_fit: usize = if (gpos + 20 <= gctrl_cap) @min((gctrl_cap - gpos - 16) / 4, placed_gfds.len) else 0;

                    for (0..nfds) |fi| {
                        const r_hfd: c_int = std.mem.readInt(i32, hctrl[hpos + host_hdr_sz + fi * 4 ..][0..4], .little);
                        if (r_hfd < 0) continue;
                        if (placed_cnt >= max_fit) {
                            _ = host_c.close(r_hfd);
                            out_lflags |= 0x08; // MSG_CTRUNC
                            continue;
                        }
                        const vpty_opt = lookupVirtualPtyByIno(hostFdIno(r_hfd), true);
                        var st_val: c_int = 0;
                        var st_len: u32 = @sizeOf(c_int);
                        const is_sock = if (vpty_opt == null) host_c.getsockopt(r_hfd, sock_sol_level, sock_so_type, &st_val, &st_len) == 0 else false;
                        const fd_tty = (vpty_opt != null) or (!is_sock and (host_c.isatty(r_hfd) != 0));
                        if ((is_sock or vpty_opt != null) and (comptime is_darwin)) {
                            const one: c_int = 1;
                            _ = host_c.setsockopt(r_hfd, 0xffff, 0x1022, &one, @sizeOf(c_int)); // SO_NOSIGPIPE
                        } else if (!is_sock and !fd_tty and (comptime is_darwin)) {
                            _ = host_c.fcntl(r_hfd, 73, @as(c_int, 1)); // F_SETNOSIGPIPE
                        }
                        const h_fl = host_c.fcntl(r_hfd, 3, @as(c_int, 0));
                        const fd_nb = (h_fl >= 0 and (h_fl & 0x0004) != 0);

                        fdt.lock.lock();
                        const new_gfd_opt = fdt.allocSlotLocked(3);
                        if (new_gfd_opt) |ng| {
                            if (vpty_opt) |vp| {
                                fdt.slots[@intCast(ng)] = .{
                                    .kind = .host_file_or_pipe,
                                    .host_fd = r_hfd,
                                    .host_owned = true,
                                    .cloexec = cmsg_cloexec,
                                    .nonblock = fd_nb,
                                    .is_tty = true,
                                    .is_pty_master = vp.is_master,
                                    .is_virtual_pty = true,
                                    .pty_index = vp.pty_index,
                                    .tty_ofd = fdt.allocTtyOfdLocked(fd_nb),
                                };
                                if (vp.is_master) {
                                    fdt.paths[@intCast(ng)].set("/dev/ptmx");
                                } else {
                                    var gp_buf: [32]u8 = undefined;
                                    const gp = std.fmt.bufPrint(&gp_buf, "/dev/pts/{d}", .{vp.pty_index}) catch "/dev/pts/1";
                                    fdt.paths[@intCast(ng)].set(gp);
                                }
                            } else {
                                fdt.slots[@intCast(ng)] = .{
                                    .kind = if (is_sock) .host_socket else .host_file_or_pipe,
                                    .host_fd = r_hfd,
                                    .host_owned = true,
                                    .cloexec = cmsg_cloexec,
                                    .nonblock = fd_nb,
                                    .is_tty = fd_tty,
                                    .tty_ofd = if (fd_tty) fdt.allocTtyOfdLocked(fd_nb) else 0,
                                    .sock_domain = 1,
                                    .sock_type = if (is_sock and st_val > 0) st_val else 1,
                                };
                                fdt.paths[@intCast(ng)].set("/scm_rights");
                            }
                            placed_gfds[placed_cnt] = ng;
                            placed_cnt += 1;
                        } else {
                            if (vpty_opt) |vp| {
                                if (vp.is_master) releasePtyMaster(vp.pty_index);
                            }
                            _ = host_c.close(r_hfd);
                            out_lflags |= 0x08; // MSG_CTRUNC
                        }
                        fdt.lock.unlock();
                    }

                    if (placed_cnt > 0) {
                        const raw_g_len = 16 + placed_cnt * 4;
                        std.mem.writeInt(u64, gctrl_buf[gpos..][0..8], raw_g_len, .little);
                        std.mem.writeInt(i32, gctrl_buf[gpos + 8 ..][0..4], 1, .little); // SOL_SOCKET
                        std.mem.writeInt(i32, gctrl_buf[gpos + 12 ..][0..4], 1, .little); // SCM_RIGHTS
                        for (0..placed_cnt) |pi| {
                            std.mem.writeInt(i32, gctrl_buf[gpos + 16 + pi * 4 ..][0..4], placed_gfds[pi], .little);
                        }
                        const adv = @min(cmsgAlign(raw_g_len, 8), gctrl_cap - gpos);
                        gpos += @max(adv, raw_g_len);
                        out_ctrllen = gpos;
                    }
                }
                const step = cmsgAlign(hc_len, host_align);
                if (step == 0 or hpos + step > hctrl_len) break;
                hpos += step;
            }
            if (out_ctrllen > 0) {
                if (!proc.memWriteBytesWritable(ctrl_ptr, gctrl_buf[0..@intCast(out_ctrllen)])) return -LinuxErr.EFAULT;
            }
        }
        if (!proc.memWriteU64(msghdr_ptr +% 40, out_ctrllen)) return -LinuxErr.EFAULT;
        if (!proc.memWriteU32(msghdr_ptr +% 48, @bitCast(out_lflags))) return -LinuxErr.EFAULT;
        return @intCast(un);
    }
}

fn sysSendRecvMmsg(
    proc: *vm_mod.GuestProcess,
    thr: *vm_mod.GuestThread,
    fdt: *GuestFdTable,
    is_send: bool,
    fd: i32,
    msgvec_ptr: u64,
    vlen_u: u32,
    flags: u32,
) i64 {
    const cnt = @min(vlen_u, 64);
    if (cnt == 0) return 0;
    var done: i64 = 0;
    for (0..cnt) |i| {
        const entry_ptr = msgvec_ptr +% @as(u64, i) * 64; // sizeof(struct mmsghdr) = 64
        const rc = sysSendRecvMsg(proc, thr, fdt, is_send, fd, entry_ptr, if (i > 0) (flags | 0x40) else flags);
        if (rc < 0) return if (done > 0) done else rc;
        if (!proc.memWriteU32(entry_ptr +% 56, @intCast(rc))) return if (done > 0) done else -LinuxErr.EFAULT;
        done += 1;
        if (!is_send) break;
    }
    return done;
}

fn mapSockOptLevelName(level: u32, optname: u32) ?struct { level: c_int, name: c_int } {
    if (comptime !is_darwin) return .{ .level = @bitCast(level), .name = @bitCast(optname) };
    if (level == 1) { // SOL_SOCKET -> 0xffff
        const hn: c_int = switch (optname) {
            2 => 0x0004, // SO_REUSEADDR
            3 => 0x1008, // SO_TYPE
            4 => 0x1007, // SO_ERROR
            5 => 0x0010, // SO_DONTROUTE
            6 => 0x0020, // SO_BROADCAST
            7 => 0x1001, // SO_SNDBUF
            8 => 0x1002, // SO_RCVBUF
            9 => 0x0008, // SO_KEEPALIVE
            10 => 0x0100, // SO_OOBINLINE
            13 => 0x0080, // SO_LINGER
            15 => 0x0200, // SO_REUSEPORT
            30 => 0x0002, // SO_ACCEPTCONN
            else => return null,
        };
        return .{ .level = 0xffff, .name = hn };
    }
    if (level == 6 and optname == 1) return .{ .level = 6, .name = 1 }; // IPPROTO_TCP, TCP_NODELAY
    if (level == 41 and optname == 26) return .{ .level = 41, .name = 27 }; // IPPROTO_IPV6, IPV6_V6ONLY
    return null;
}

fn sysSetsockopt(proc: *vm_mod.GuestProcess, fdt: *GuestFdTable, fd: i32, level: u32, optname: u32, optval_ptr: u64, optlen: u32) i64 {
    const slot = fdt.getSlotCopy(fd) orelse return -LinuxErr.EBADF;
    if (slot.kind != .host_socket) return -LinuxErr.ENOTSOCK;
    const mapped = mapSockOptLevelName(level, optname) orelse return 0; // accept benign unsupported Linux sockopts cleanly
    if (optlen == 0 or optlen > 64) return 0;
    var buf: [64]u8 = @splat(0);
    if (!proc.memReadBytes(optval_ptr, buf[0..optlen])) return -LinuxErr.EFAULT;
    return if (host_c.setsockopt(slot.host_fd, mapped.level, mapped.name, &buf, optlen) != 0) currentNegErrno() else 0;
}

fn sysGetsockopt(proc: *vm_mod.GuestProcess, fdt: *GuestFdTable, fd: i32, level: u32, optname: u32, optval_ptr: u64, optlen_ptr: u64) i64 {
    const slot = fdt.getSlotCopy(fd) orelse return -LinuxErr.EBADF;
    if (slot.kind != .host_socket) return -LinuxErr.ENOTSOCK;
    var len = proc.memReadU32(optlen_ptr) orelse return -LinuxErr.EFAULT;
    if (len == 0 or len > 64) return -LinuxErr.EINVAL;
    if (level == 1 and optname == 38) { // SO_PROTOCOL
        var proto_bytes: [4]u8 = @splat(0);
        const wn = @min(len, 4);
        if (!proc.memWriteBytes(optval_ptr, proto_bytes[0..wn])) return -LinuxErr.EFAULT;
        if (!proc.memWriteU32(optlen_ptr, wn)) return -LinuxErr.EFAULT;
        return 0;
    }
    if (level == 1 and optname == 39) { // SO_DOMAIN
        const g_fam: u32 = hostFamilyToGuest(@intCast(@max(slot.sock_domain, 0)));
        var fam_bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &fam_bytes, g_fam, .little);
        const wn = @min(len, 4);
        if (!proc.memWriteBytes(optval_ptr, fam_bytes[0..wn])) return -LinuxErr.EFAULT;
        if (!proc.memWriteU32(optlen_ptr, wn)) return -LinuxErr.EFAULT;
        return 0;
    }
    if (level == 1 and optname == 17) { // SO_PEERCRED
        var cred: [12]u8 = undefined;
        std.mem.writeInt(i32, cred[0..4], @intCast(proc.pid), .little);
        std.mem.writeInt(u32, cred[4..8], 1000, .little);
        std.mem.writeInt(u32, cred[8..12], 1000, .little);
        const wn = @min(len, 12);
        if (!proc.memWriteBytes(optval_ptr, cred[0..wn])) return -LinuxErr.EFAULT;
        if (!proc.memWriteU32(optlen_ptr, wn)) return -LinuxErr.EFAULT;
        return 0;
    }
    const mapped = mapSockOptLevelName(level, optname) orelse {
        var zero: [64]u8 = @splat(0);
        _ = proc.memWriteBytes(optval_ptr, zero[0..len]);
        return 0;
    };
    var buf: [64]u8 = @splat(0);
    if (host_c.getsockopt(slot.host_fd, mapped.level, mapped.name, &buf, &len) != 0) return currentNegErrno();
    if (level == 1 and optname == 4 and len >= 4) { // SO_ERROR translate Darwin errno -> positive Linux errno!
        const herr = std.mem.readInt(i32, buf[0..4], .little);
        if (herr > 0) {
            const lerr: i32 = @intCast(-darwinErrnoToLinux(herr));
            std.mem.writeInt(i32, buf[0..4], lerr, .little);
        }
    }
    if (!proc.memWriteBytes(optval_ptr, buf[0..len])) return -LinuxErr.EFAULT;
    if (!proc.memWriteU32(optlen_ptr, len)) return -LinuxErr.EFAULT;
    return 0;
}

fn isElfOnHost(hz: [*:0]const u8) bool {
    const fp = std.c.fopen(hz, "rb") orelse return false;
    defer _ = std.c.fclose(fp);
    var hdr: [20]u8 = undefined;
    if (std.c.fread(&hdr, 1, 20, fp) < 20) return false;
    return hdr[0] == 0x7F and hdr[1] == 'E' and hdr[2] == 'L' and hdr[3] == 'F' and hdr[4] == 2;
}

fn sysExecve(proc: *vm_mod.GuestProcess, thr: *vm_mod.GuestThread, path_ptr: u64, argv_ptr: u64, envp_ptr: u64) i64 {
    var pbuf: [1024]u8 = undefined;
    const raw_path = proc.memReadCString(path_ptr, &pbuf) orelse return -LinuxErr.EFAULT;
    var clean_buf: [1024]u8 = undefined;
    var host_buf: [1024]u8 = undefined;
    const target = resolveVfsTarget(proc, thr, -100, raw_path, &host_buf, &clean_buf);

    var is_elf = false;
    var host_exe_slice: []const u8 = "";
    var self_exe_buf: [1024]u8 = undefined;
    if (target) |t| {
        if (t == .host) {
            if (isElfOnHost(t.host.ptr)) {
                is_elf = true;
                host_exe_slice = t.host;
            }
        } else if (t == .proc_self_exe) {
            if (bundle.bufPrintZ(&self_exe_buf, "{s}", .{proc.exeSlice()})) |ez| {
                if (isElfOnHost(ez.ptr)) {
                    is_elf = true;
                    host_exe_slice = ez;
                }
            } else |_| {}
        }
    }

    const base_prog = std.fs.path.basename(raw_path);
    if (!is_elf) {
        if (proc.can_exec_fn) |check_fn| {
            if (!check_fn(raw_path) and !check_fn(base_prog)) {
                return -LinuxErr.ENOENT;
            }
        } else if (proc.shell_exec_fn == null) {
            return -LinuxErr.ENOENT;
        }
    }

    const alloc = std.heap.c_allocator;
    const argv_list = readGuestStringArray(proc, argv_ptr) catch return -LinuxErr.EFAULT;
    const envp_list = readGuestStringArray(proc, envp_ptr) catch {
        for (argv_list) |s| alloc.free(s);
        alloc.free(argv_list);
        return -LinuxErr.EFAULT;
    };

    const fdt = activeFdTable(proc, thr);
    var child_is_tty = false;
    var child_rows: u16 = proc.tty_rows.load(.acquire);
    var child_cols: u16 = proc.tty_cols.load(.acquire);
    if (fdt.getSlotCopy(1) orelse fdt.getSlotCopy(0)) |tty_s| {
        if (tty_s.is_tty) {
            child_is_tty = true;
            if (tty_s.pty_index > 0) {
                const pws = getPtyWinsize(tty_s.pty_index);
                if (pws.ws_row > 0) child_rows = pws.ws_row;
                if (pws.ws_col > 0) child_cols = pws.ws_col;
            }
        }
    }
    const c_in = fdt.dupHostForExec(0, false);
    const c_out = fdt.dupHostForExec(1, true);
    const c_err = fdt.dupHostForExec(2, true);

    // Close FD_CLOEXEC descriptors so parent exec-error pipe wakes cleanly!
    {
        fdt.lock.lock();
        for (&fdt.slots, 0..) |*s, idx| {
            if (s.kind != .empty and s.cloexec) {
                fdt.closeSlotLocked(idx);
            }
        }
        fdt.lock.unlock();
    }

    const cpid = allocGlobalSyntheticPid();
    const child_pgid: u32 = if (thr.vfork_state) |vf|
        (if (vf.set_own_pgid) cpid else if (vf.explicit_pgid != 0) vf.explicit_pgid else proc.pgid)
    else
        proc.pgid;
    var has_hub_arg = false;
    for (argv_list) |arg| {
        if (std.mem.eql(u8, arg, "--hub") or std.mem.startsWith(u8, arg, "--hub=")) {
            has_hub_arg = true;
            break;
        }
    }
    const is_detached = (if (thr.vfork_state) |vf| (vf.setsid_called or child_pgid != proc.pgid) else false) or has_hub_arg;

    updateSyntheticPidMeta(cpid, proc.pid, child_pgid, if (is_elf) host_exe_slice else raw_path);
    const child = proc.children.registerChild(cpid, child_pgid) orelse {
        releaseGlobalSyntheticPid(cpid);
        if (c_in > 2) _ = host_c.close(c_in);
        if (c_out > 2) _ = host_c.close(c_out);
        if (c_err > 2) _ = host_c.close(c_err);
        for (argv_list) |s| alloc.free(s);
        alloc.free(argv_list);
        for (envp_list) |s| alloc.free(s);
        alloc.free(envp_list);
        return -LinuxErr.ENOMEM;
    };
    if (is_detached) proc.children.markDetached(child);

    if (is_elf) {
        const th = vm_mod.spawnNestedChildElfThread(
            proc,
            child.state.?,
            host_exe_slice,
            activeCwd(proc, thr),
            argv_list,
            envp_list,
            c_in,
            c_out,
            c_err,
            child_is_tty,
            child_rows,
            child_cols,
        );
        child.thread = th;
        if (th == null) proc.children.markDone(child, 127);
        for (argv_list) |s| alloc.free(s);
        alloc.free(argv_list);
        for (envp_list) |s| alloc.free(s);
        alloc.free(envp_list);
    } else {
        const ctx = alloc.create(ChildHookCtx) catch {
            proc.children.markDone(child, 127);
            if (c_in > 2) _ = host_c.close(c_in);
            if (c_out > 2) _ = host_c.close(c_out);
            if (c_err > 2) _ = host_c.close(c_err);
            for (argv_list) |s| alloc.free(s);
            alloc.free(argv_list);
            for (envp_list) |s| alloc.free(s);
            alloc.free(envp_list);
            return -LinuxErr.ENOMEM;
        };
        ctx.* = .{
            .child_state = child.state.?.retain(),
            .hook_fn = proc.shell_exec_fn,
            .cwd = alloc.dupe(u8, activeCwd(proc, thr)) catch "",
            .prog = alloc.dupe(u8, raw_path) catch "",
            .argv = argv_list,
            .envp = envp_list,
            .stdin_fd = c_in,
            .stdout_fd = c_out,
            .stderr_fd = c_err,
        };
        child.thread = std.Thread.spawn(.{ .stack_size = vm_mod.GuestHostThreadStackSize }, childHookWorker, .{ctx}) catch null;
        if (child.thread == null) {
            proc.children.markDone(child, 127);
            freeChildHookCtx(ctx);
        }
    }

    if (thr.vfork_state) |vf| {
        _ = host_c.pthread_mutex_lock(&vf.mutex);
        vf.result_pid = @intCast(cpid);
        vf.completed.store(true, .release);
        _ = host_c.pthread_cond_broadcast(&vf.cond);
        _ = host_c.pthread_mutex_unlock(&vf.mutex);
        thr.halted = true;
        thr.exit_code = 0;
        return 0;
    }

    // Direct execve without prior vfork: wait for child completion and exit parent
    _ = proc.children.waitChild(proc, @intCast(cpid), 0);
    proc.requestExit(0);
    thr.halted = true;
    return 0;
}

test "linux_syscalls: linuxMakeDev round-trip and negative Darwin dev_t conversion" {
    try std.testing.expectEqual(@as(u64, 0), linuxMakeDev(0, 0));
    try std.testing.expectEqual(@as(u32, 0), linuxDevMajor(0));
    try std.testing.expectEqual(@as(u32, 0), linuxDevMinor(0));

    const pts0 = linuxMakeDev(136, 0);
    try std.testing.expectEqual(@as(u64, 0x8800), pts0);
    try std.testing.expectEqual(@as(u32, 136), linuxDevMajor(pts0));
    try std.testing.expectEqual(@as(u32, 0), linuxDevMinor(pts0));

    const apfs_dev = linuxMakeDev(129, 4);
    try std.testing.expectEqual(@as(u32, 129), linuxDevMajor(apfs_dev));
    try std.testing.expectEqual(@as(u32, 4), linuxDevMinor(apfs_dev));

    const max_darwin = linuxMakeDev(255, 0x00ff_ffff);
    try std.testing.expectEqual(@as(u32, 255), linuxDevMajor(max_darwin));
    try std.testing.expectEqual(@as(u32, 0x00ff_ffff), linuxDevMinor(max_darwin));

    const neg_apfs: i32 = @bitCast(@as(u32, 0x8100_0004));
    try std.testing.expect(neg_apfs < 0);
    const conv_apfs = hostDevToLinux(neg_apfs);
    const conv_min_i32 = hostDevToLinux(@as(i32, std.math.minInt(i32)));
    const conv_neg_one = hostDevToLinux(@as(i32, -1));
    const conv_zero = hostDevToLinux(@as(i32, 0));

    try std.testing.expectEqual(@as(u64, 0), conv_zero);
    try std.testing.expect(conv_apfs != conv_min_i32);
    try std.testing.expect(conv_apfs != conv_neg_one);
    try std.testing.expect(conv_min_i32 != conv_neg_one);

    if (comptime is_darwin) {
        try std.testing.expectEqual(@as(u32, 0x81), linuxDevMajor(conv_apfs));
        try std.testing.expectEqual(@as(u32, 4), linuxDevMinor(conv_apfs));
        try std.testing.expectEqual(@as(u32, 0x80), linuxDevMajor(conv_min_i32));
        try std.testing.expectEqual(@as(u32, 0), linuxDevMinor(conv_min_i32));
        try std.testing.expectEqual(@as(u32, 0xff), linuxDevMajor(conv_neg_one));
        try std.testing.expectEqual(@as(u32, 0x00ff_ffff), linuxDevMinor(conv_neg_one));
    }
}

test "linux_syscalls: hostStatToLinuxStatArm64 and statToStatx handle negative dev/rdev and out-of-range fields" {
    if (comptime !has_posix_vm or is_linux) return;

    var st = std.mem.zeroes(std.c.Stat);
    st.dev = @bitCast(@as(u32, 0x8100_0004));
    st.rdev = @bitCast(@as(u32, 0x8800_0007));
    st.ino = 42;
    st.mode = 0o100644;
    st.nlink = 2;
    st.size = -123;
    st.blocks = -5;
    st.blksize = 16;
    if (comptime is_darwin) {
        st.atimespec = .{ .sec = 1700000000, .nsec = -10 };
        st.mtimespec = .{ .sec = 1700000001, .nsec = 1_500_000_000 };
        st.ctimespec = .{ .sec = 1700000002, .nsec = 999_999_999 };
    }

    const lstat = hostStatToLinuxStatArm64(st);
    try std.testing.expectEqual(linuxMakeDev(0x81, 4), lstat.st_dev);
    try std.testing.expectEqual(linuxMakeDev(0x88, 7), lstat.st_rdev);
    try std.testing.expectEqual(@as(u64, 42), lstat.st_ino);
    try std.testing.expectEqual(@as(u32, 0o100644), lstat.st_mode);
    try std.testing.expectEqual(@as(u32, 2), lstat.st_nlink);
    try std.testing.expectEqual(@as(i64, 0), lstat.st_size);
    try std.testing.expectEqual(@as(i64, 0), lstat.st_blocks);
    try std.testing.expectEqual(@as(i64, 0), lstat.st_atime_nsec);
    if (comptime is_darwin) {
        try std.testing.expectEqual(@as(i64, 999_999_999), lstat.st_mtime_nsec);
        try std.testing.expectEqual(@as(i64, 999_999_999), lstat.st_ctime_nsec);
    }

    var sx_in = lstat;
    sx_in.st_blksize = 16;
    sx_in.st_atime_nsec = -7;
    sx_in.st_mtime_nsec = 2_000_000_000;
    const sx = statToStatx(sx_in);
    try std.testing.expectEqual(@as(u32, 512), sx.stx_blksize);
    try std.testing.expectEqual(@as(u32, 0), sx.stx_atime_nsec);
    try std.testing.expectEqual(@as(u32, 999_999_999), sx.stx_mtime_nsec);
    try std.testing.expectEqual(@as(u32, 0x81), sx.stx_dev_major);
    try std.testing.expectEqual(@as(u32, 4), sx.stx_dev_minor);
    try std.testing.expectEqual(@as(u32, 0x88), sx.stx_rdev_major);
    try std.testing.expectEqual(@as(u32, 7), sx.stx_rdev_minor);
}

test "linux_syscalls: O_PATH|O_NOFOLLOW maps to Darwin O_SYMLINK and lexCleanPath handles >520-byte paths" {
    if (comptime is_darwin) {
        const l_opath: u32 = 0o10000000;
        const l_nofollow: u32 = 0o100000;
        const l_cloexec: u32 = 0o2000000;
        try std.testing.expectEqual(@as(c_int, 0x0020_0000 | 0x0100_0000), linuxOpenFlagsToHost(l_opath | l_nofollow | l_cloexec));
        try std.testing.expectEqual(@as(c_int, 0), linuxOpenFlagsToHost(l_opath | 2));
    }

    var raw_buf: [700]u8 = undefined;
    var rlen: usize = 0;
    const seg = "/very_long_directory_segment";
    for (0..20) |_| {
        @memcpy(raw_buf[rlen .. rlen + seg.len], seg);
        rlen += seg.len;
    }
    const tail = "/target.txt";
    @memcpy(raw_buf[rlen .. rlen + tail.len], tail);
    rlen += tail.len;
    try std.testing.expect(rlen > 520);

    var clean_buf: [1024]u8 = undefined;
    const cleaned = lexCleanPath(raw_buf[0..rlen], &clean_buf).?;
    try std.testing.expectEqual(rlen, cleaned.len);
    try std.testing.expect(std.mem.endsWith(u8, cleaned, tail));
}

test "linux_syscalls: shared TTY open-file-description nonblock propagation via dup, FIONBIO, and F_SETFL" {
    if (comptime !has_posix_vm) return;

    var sv: [2]c_int = .{ -1, -1 };
    try std.testing.expectEqual(@as(c_int, 0), host_c.socketpair(1, 1, 0, &sv));
    defer {
        if (sv[0] >= 0) _ = host_c.close(sv[0]);
        if (sv[1] >= 0) _ = host_c.close(sv[1]);
    }

    const proc = try std.heap.c_allocator.create(vm_mod.GuestProcess);
    proc.initInPlace(.{
        .stdin_fd = sv[1],
        .stdout_fd = sv[1],
        .stderr_fd = sv[1],
        .own_stdio_fds = false,
        .is_tty = true,
    });
    defer {
        proc.deinit();
        std.heap.c_allocator.destroy(proc);
    }

    var thr: vm_mod.GuestThread = undefined;
    thr.initInPlace(proc, proc.pid, vm_mod.GuestStackTop - 4096, 0x40_0000);
    _ = proc.mapRegion(0x41_0000, vm_mod.PageSize, 3) orelse return error.OutOfMemory;
    const fdt = &proc.fd_table;

    // 1. dup(stdin=0) shares stdin's tty_ofd while stdout(1) has its own tty_ofd
    const dup_fd: i32 = @intCast(sysDupRange(fdt, 0, 3, false));
    try std.testing.expect(dup_fd >= 3);
    try std.testing.expect(fdt.getSlotCopy(0).?.tty_ofd != 0);
    try std.testing.expectEqual(fdt.getSlotCopy(0).?.tty_ofd, fdt.getSlotCopy(dup_fd).?.tty_ofd);
    try std.testing.expect(fdt.getSlotCopy(0).?.tty_ofd != fdt.getSlotCopy(1).?.tty_ofd);

    // ioctl(dup_fd, FIONBIO, &1) marks both dup_fd and fd 0 non-blocking, leaves fd 1 blocking,
    // and never sets kernel O_NONBLOCK on the underlying socketpair fd sv[1].
    try std.testing.expect(proc.memWriteU32(0x41_0000, 1));
    try std.testing.expectEqual(@as(i64, 0), sysIoctl(proc, &thr, fdt, dup_fd, 0x5421, 0x41_0000));
    try std.testing.expect(fdt.getSlotCopy(dup_fd).?.nonblock);
    try std.testing.expect(fdt.getSlotCopy(0).?.nonblock);
    try std.testing.expect(!fdt.getSlotCopy(1).?.nonblock);
    try std.testing.expectEqual(@as(i64, 0o4000), sysFcntl(proc, fdt, 0, 3, 0));
    try std.testing.expectEqual(@as(i64, 0), sysFcntl(proc, fdt, 1, 3, 0));

    const host_nb: c_int = if (is_linux) 0o4000 else 0x0004;
    const fl_after = host_c.fcntl(sv[1], 3, @as(c_int, 0));
    try std.testing.expect(fl_after >= 0);
    try std.testing.expectEqual(@as(c_int, 0), fl_after & host_nb);

    // 2. Two separate open("/dev/tty") calls have independent tty_ofds, while dup shares the same tty_ofd
    const tty_path = "/dev/tty\x00";
    try std.testing.expect(proc.memWriteBytes(0x41_0100, tty_path));
    const tty_a: i32 = @intCast(sysOpenAt(proc, &thr, -100, 0x41_0100, 0o2, 0));
    const tty_b: i32 = @intCast(sysOpenAt(proc, &thr, -100, 0x41_0100, 0o2, 0));
    try std.testing.expect(tty_a >= 3 and tty_b >= 3 and tty_a != tty_b);
    const tty_a_dup: i32 = @intCast(sysDupRange(fdt, tty_a, 3, false));
    try std.testing.expect(fdt.getSlotCopy(tty_a).?.tty_ofd != fdt.getSlotCopy(tty_b).?.tty_ofd);
    try std.testing.expectEqual(fdt.getSlotCopy(tty_a).?.tty_ofd, fdt.getSlotCopy(tty_a_dup).?.tty_ofd);

    try std.testing.expectEqual(@as(i64, 0), sysFcntl(proc, fdt, tty_a, 4, 0o4000));
    try std.testing.expect(fdt.getSlotCopy(tty_a).?.nonblock);
    try std.testing.expect(fdt.getSlotCopy(tty_a_dup).?.nonblock);
    try std.testing.expect(!fdt.getSlotCopy(tty_b).?.nonblock);
}

test "linux_syscalls: virtual PTY (/dev/ptmx, /dev/pts/N, TIOCGPTPEER, SCM_RIGHTS, ttyname stat, and slave EOF)" {
    if (comptime !has_posix_vm) return;

    setForceVirtualPtyForTesting(true);
    defer setForceVirtualPtyForTesting(false);

    const proc = try std.heap.c_allocator.create(vm_mod.GuestProcess);
    proc.initInPlace(.{
        .stdin_fd = -1,
        .stdout_fd = -1,
        .stderr_fd = -1,
        .own_stdio_fds = false,
        .is_tty = true,
        .tty_rows = 24,
        .tty_cols = 80,
    });
    defer {
        proc.deinit();
        std.heap.c_allocator.destroy(proc);
    }

    var thr: vm_mod.GuestThread = undefined;
    thr.initInPlace(proc, proc.pid, vm_mod.GuestStackTop - 4096, 0x40_0000);
    _ = proc.mapRegion(0x41_0000, 2 * vm_mod.PageSize, 3) orelse return error.OutOfMemory;
    const fdt = &proc.fd_table;

    // 1. open("/dev/ptmx", O_RDWR|O_NOCTTY|O_NONBLOCK|O_CLOEXEC) -> TIOCGPTN / TIOCSPTLCK / TIOCGPTLCK
    try std.testing.expect(proc.memWriteBytes(0x41_0000, "/dev/ptmx\x00"));
    const ptmx_fd: i32 = @intCast(sysOpenAt(proc, &thr, -100, 0x41_0000, 0o2 | 0o400 | 0o4000 | 0o2000000, 0));
    try std.testing.expect(ptmx_fd >= 3);
    try std.testing.expect(fdt.getSlotCopy(ptmx_fd).?.is_tty);
    try std.testing.expect(fdt.getSlotCopy(ptmx_fd).?.is_pty_master);
    try std.testing.expect(fdt.getSlotCopy(ptmx_fd).?.is_virtual_pty);

    try std.testing.expectEqual(@as(i64, 0), sysIoctl(proc, &thr, fdt, ptmx_fd, 0x8004_5430, 0x41_0080)); // TIOCGPTN
    const pty_n = proc.memReadU32(0x41_0080) orelse return error.Fault;
    try std.testing.expect(pty_n >= 1);

    try std.testing.expect(proc.memWriteU32(0x41_0084, 0));
    try std.testing.expectEqual(@as(i64, 0), sysIoctl(proc, &thr, fdt, ptmx_fd, 0x4004_5431, 0x41_0084)); // TIOCSPTLCK
    try std.testing.expect(proc.memWriteU32(0x41_0088, 1));
    try std.testing.expectEqual(@as(i64, 0), sysIoctl(proc, &thr, fdt, ptmx_fd, 0x8004_5439, 0x41_0088)); // TIOCGPTLCK
    try std.testing.expectEqual(@as(u32, 0), proc.memReadU32(0x41_0088).?);

    // 2. open("/dev/pts/<N>") and TIOCGPTPEER
    var pts_path_buf: [32:0]u8 = @splat(0);
    const pts_path = std.fmt.bufPrintSentinel(&pts_path_buf, "/dev/pts/{d}", .{pty_n}, 0) catch unreachable;
    try std.testing.expect(proc.memWriteBytes(0x41_0100, pts_path[0 .. pts_path.len + 1]));
    const pts_fd: i32 = @intCast(sysOpenAt(proc, &thr, -100, 0x41_0100, 0o2 | 0o400, 0));
    try std.testing.expect(pts_fd >= 3);

    const peer_fd: i32 = @intCast(sysIoctl(proc, &thr, fdt, ptmx_fd, 0x5441, 0o2000000)); // TIOCGPTPEER
    try std.testing.expect(peer_fd >= 3);
    try std.testing.expect(fdt.getSlotCopy(peer_fd).?.is_tty);
    try std.testing.expect(!fdt.getSlotCopy(peer_fd).?.is_pty_master);

    // 3. TIOCSWINSZ/TIOCGWINSZ round-trip (42, 132) isolated from proc.tty_rows/tty_cols (24, 80)
    const set_ws = LinuxWinsize{ .ws_row = 42, .ws_col = 132 };
    try std.testing.expect(proc.memWriteBytes(0x41_0200, std.mem.asBytes(&set_ws)));
    try std.testing.expectEqual(@as(i64, 0), sysIoctl(proc, &thr, fdt, ptmx_fd, 0x5414, 0x41_0200));
    var got_ws: LinuxWinsize = .{};
    try std.testing.expectEqual(@as(i64, 0), sysIoctl(proc, &thr, fdt, pts_fd, 0x5413, 0x41_0240));
    try std.testing.expect(proc.memReadBytes(0x41_0240, std.mem.asBytes(&got_ws)));
    try std.testing.expectEqual(@as(u16, 42), got_ws.ws_row);
    try std.testing.expectEqual(@as(u16, 132), got_ws.ws_col);
    try std.testing.expectEqual(@as(u16, 24), proc.tty_rows.load(.acquire));
    try std.testing.expectEqual(@as(u16, 80), proc.tty_cols.load(.acquire));

    // 4. stat("/dev/pts/<N>") and fstat(pts_fd) share st_dev and st_ino (for ttyname_r)
    var st_path: LinuxStatArm64 = .{};
    var st_fd: LinuxStatArm64 = .{};
    try std.testing.expectEqual(@as(i64, 0), sysNewfstatat(proc, &thr, -100, 0x41_0100, 0x41_0300, 0));
    try std.testing.expectEqual(@as(i64, 0), sysFstat(proc, fdt, pts_fd, 0x41_0380));
    try std.testing.expect(proc.memReadBytes(0x41_0300, std.mem.asBytes(&st_path)));
    try std.testing.expect(proc.memReadBytes(0x41_0380, std.mem.asBytes(&st_fd)));
    try std.testing.expectEqual(st_path.st_dev, st_fd.st_dev);
    try std.testing.expectEqual(st_path.st_ino, st_fd.st_ino);

    // 5. SCM_RIGHTS sendmsg/recvmsg preserves .is_tty and "/dev/pts/<N>"
    try std.testing.expectEqual(@as(i64, 0), sysSocketPair(proc, fdt, 1, 1, 0, 0x41_0400));
    const sv0 = @as(i32, @bitCast(proc.memReadU32(0x41_0400).?));
    const sv1 = @as(i32, @bitCast(proc.memReadU32(0x41_0404).?));

    try std.testing.expect(proc.memWriteBytes(0x41_0500, "S"));
    const siov = [2]u64{ 0x41_0500, 1 };
    try std.testing.expect(proc.memWriteBytes(0x41_0520, std.mem.asBytes(&siov)));
    var sctrl: [24]u8 = @splat(0);
    std.mem.writeInt(u64, sctrl[0..8], 20, .little);
    std.mem.writeInt(i32, sctrl[8..12], 1, .little); // SOL_SOCKET
    std.mem.writeInt(i32, sctrl[12..16], 1, .little); // SCM_RIGHTS
    std.mem.writeInt(i32, sctrl[16..20], pts_fd, .little);
    try std.testing.expect(proc.memWriteBytes(0x41_0540, &sctrl));
    var smsg: [56]u8 = @splat(0);
    std.mem.writeInt(u64, smsg[16..24], 0x41_0520, .little);
    std.mem.writeInt(u64, smsg[24..32], 1, .little);
    std.mem.writeInt(u64, smsg[32..40], 0x41_0540, .little);
    std.mem.writeInt(u64, smsg[40..48], 24, .little);
    try std.testing.expect(proc.memWriteBytes(0x41_0580, &smsg));
    try std.testing.expectEqual(@as(i64, 1), sysSendRecvMsg(proc, &thr, fdt, true, sv0, 0x41_0580, 0));

    const riov = [2]u64{ 0x41_0600, 8 };
    try std.testing.expect(proc.memWriteBytes(0x41_0620, std.mem.asBytes(&riov)));
    var rmsg: [56]u8 = @splat(0);
    std.mem.writeInt(u64, rmsg[16..24], 0x41_0620, .little);
    std.mem.writeInt(u64, rmsg[24..32], 1, .little);
    std.mem.writeInt(u64, rmsg[32..40], 0x41_0640, .little);
    std.mem.writeInt(u64, rmsg[40..48], 64, .little);
    try std.testing.expect(proc.memWriteBytes(0x41_0680, &rmsg));
    try std.testing.expectEqual(@as(i64, 1), sysSendRecvMsg(proc, &thr, fdt, false, sv1, 0x41_0680, 0));
    const scm_recv_fd: i32 = @bitCast(proc.memReadU32(0x41_0640 + 16).?);
    try std.testing.expect(scm_recv_fd >= 3);
    try std.testing.expect(fdt.getSlotCopy(scm_recv_fd).?.is_tty);
    try std.testing.expect(!fdt.getSlotCopy(scm_recv_fd).?.is_pty_master);
    var rp_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(pts_path, fdt.getFdPath(scm_recv_fd, &rp_buf).?);

    fdt.lock.lock();
    fdt.closeSlotLocked(@intCast(sv0));
    fdt.closeSlotLocked(@intCast(sv1));
    fdt.lock.unlock();

    // 6. Write "hello pty\n" to slave, close all slave fds, verify non-blocking master read + EOF + pselect6
    const msg_bytes = "hello pty\n";
    try std.testing.expect(proc.memWriteBytes(0x41_0700, msg_bytes));
    try std.testing.expectEqual(@as(i64, msg_bytes.len), sysWrite(proc, &thr, fdt, scm_recv_fd, 0x41_0700, msg_bytes.len, null));

    fdt.lock.lock();
    fdt.closeSlotLocked(@intCast(pts_fd));
    fdt.closeSlotLocked(@intCast(peer_fd));
    fdt.closeSlotLocked(@intCast(scm_recv_fd));
    fdt.lock.unlock();

    // Verify sysPselect6 reports ptmx_fd readable
    var sel_rfds: [8]u64 = @splat(0);
    const ptmx_u: usize = @intCast(ptmx_fd);
    sel_rfds[ptmx_u >> 6] = @as(u64, 1) << @intCast(ptmx_u & 63);
    try std.testing.expect(proc.memWriteBytes(0x41_0800, std.mem.sliceAsBytes(&sel_rfds)));
    const sel_tmo = LinuxTimespec{ .tv_sec = 0, .tv_nsec = 10_000_000 };
    try std.testing.expect(proc.memWriteBytes(0x41_0880, std.mem.asBytes(&sel_tmo)));
    try std.testing.expectEqual(@as(i64, 1), sysPselect6(proc, fdt, ptmx_fd + 1, 0x41_0800, 0, 0, 0x41_0880));

    try std.testing.expectEqual(@as(i64, msg_bytes.len), sysRead(proc, &thr, fdt, ptmx_fd, 0x41_0740, 64, null));
    var read_out: [msg_bytes.len]u8 = undefined;
    try std.testing.expect(proc.memReadBytes(0x41_0740, &read_out));
    try std.testing.expectEqualStrings(msg_bytes, &read_out);
    try std.testing.expectEqual(@as(i64, 0), sysRead(proc, &thr, fdt, ptmx_fd, 0x41_0740, 64, null)); // EOF

    fdt.lock.lock();
    fdt.closeSlotLocked(@intCast(ptmx_fd));
    fdt.lock.unlock();

    // 7. Opening and closing /dev/ptmx without opening /dev/pts/<N> cleans up cleanly
    const ptmx2_fd: i32 = @intCast(sysOpenAt(proc, &thr, -100, 0x41_0000, 0o2 | 0o400, 0));
    try std.testing.expect(ptmx2_fd >= 3);
    try std.testing.expectEqual(@as(i64, 0), sysIoctl(proc, &thr, fdt, ptmx2_fd, 0x8004_5430, 0x41_0080));
    const pty_n2 = proc.memReadU32(0x41_0080).?;
    var pts2_buf: [32:0]u8 = @splat(0);
    const pts2_path = std.fmt.bufPrintSentinel(&pts2_buf, "/dev/pts/{d}", .{pty_n2}, 0) catch unreachable;
    try std.testing.expect(proc.memWriteBytes(0x41_0900, pts2_path[0 .. pts2_path.len + 1]));
    try std.testing.expectEqual(@as(i64, 0), sysNewfstatat(proc, &thr, -100, 0x41_0900, 0x41_0300, 0));

    fdt.lock.lock();
    fdt.closeSlotLocked(@intCast(ptmx2_fd));
    fdt.lock.unlock();
    try std.testing.expectEqual(-LinuxErr.ENOENT, sysNewfstatat(proc, &thr, -100, 0x41_0900, 0x41_0300, 0));
}

test "linux_syscalls: vfork GuestFdTable.cloneFrom isolates EpollState across dup3(pts, 0/1/2) and CLOSE_RANGE_CLOEXEC" {
    if (comptime !has_posix_vm) return;

    setForceVirtualPtyForTesting(true);
    defer setForceVirtualPtyForTesting(false);

    var stdin_pipe: [2]c_int = .{ -1, -1 };
    var stdout_pipe: [2]c_int = .{ -1, -1 };
    try std.testing.expectEqual(@as(c_int, 0), host_c.pipe(&stdin_pipe));
    defer {
        _ = host_c.close(stdin_pipe[0]);
        _ = host_c.close(stdin_pipe[1]);
    }
    try std.testing.expectEqual(@as(c_int, 0), host_c.pipe(&stdout_pipe));
    defer {
        _ = host_c.close(stdout_pipe[0]);
        _ = host_c.close(stdout_pipe[1]);
    }

    const proc = try std.heap.c_allocator.create(vm_mod.GuestProcess);
    proc.initInPlace(.{
        .stdin_fd = stdin_pipe[0],
        .stdout_fd = stdout_pipe[1],
        .stderr_fd = stdout_pipe[1],
        .own_stdio_fds = false,
        .is_tty = true,
        .tty_rows = 24,
        .tty_cols = 80,
    });
    defer {
        proc.deinit();
        std.heap.c_allocator.destroy(proc);
    }

    var thr: vm_mod.GuestThread = undefined;
    thr.initInPlace(proc, proc.pid, vm_mod.GuestStackTop - 4096, 0x40_0000);
    _ = proc.mapRegion(0x41_0000, vm_mod.PageSize, 3) orelse return error.OutOfMemory;
    const fdt = &proc.fd_table;

    // 1. Register fd 0 (stdin) in epoll + create intra-table dup alias of epfd.
    const epfd: i32 = @intCast(sysEpollCreate1(fdt, 0o2000000));
    try std.testing.expect(epfd >= 3);
    const dup_epfd: i32 = @intCast(sysDupRange(fdt, epfd, 3, false));
    try std.testing.expect(dup_epfd > epfd);

    const watch_ev = LinuxEpollEventArm64{ .events = 0x001, .data = 0xAA00 };
    try std.testing.expect(proc.memWriteBytes(0x41_0000, std.mem.asBytes(&watch_ev)));
    try std.testing.expectEqual(@as(i64, 0), sysEpollCtl(proc, fdt, epfd, 1, 0, 0x41_0000));

    // 2. Open virtual PTY pair (/dev/ptmx -> /dev/pts/<N>) before vfork clone.
    try std.testing.expect(proc.memWriteBytes(0x41_0040, "/dev/ptmx\x00"));
    const ptmx_fd: i32 = @intCast(sysOpenAt(proc, &thr, -100, 0x41_0040, 0o2 | 0o400 | 0o4000 | 0o2000000, 0));
    try std.testing.expect(ptmx_fd >= 3);
    try std.testing.expectEqual(@as(i64, 0), sysIoctl(proc, &thr, fdt, ptmx_fd, 0x8004_5430, 0x41_0080));
    const pty_n = proc.memReadU32(0x41_0080).?;
    var pts_buf: [32:0]u8 = @splat(0);
    const pts_path = std.fmt.bufPrintSentinel(&pts_buf, "/dev/pts/{d}", .{pty_n}, 0) catch unreachable;
    try std.testing.expect(proc.memWriteBytes(0x41_00C0, pts_path[0 .. pts_path.len + 1]));
    const pts_fd: i32 = @intCast(sysOpenAt(proc, &thr, -100, 0x41_00C0, 0o2 | 0o400, 0));
    try std.testing.expect(pts_fd >= 3);

    // 3. Simulate vfork clone + child dup3(pts_fd, 0/1/2, 0) + CLOSE_RANGE_CLOEXEC + CLOEXEC sweep + closeAll.
    var vf: VforkState = undefined;
    vf.initInPlace();
    vf.fd_table.cloneFrom(fdt);
    thr.vfork_state = &vf;
    defer {
        thr.vfork_state = null;
        vf.fd_table.closeAll();
    }

    try std.testing.expect(vf.fd_table.slots[@intCast(epfd)].epoll != null);
    try std.testing.expect(vf.fd_table.slots[@intCast(epfd)].epoll.? == vf.fd_table.slots[@intCast(dup_epfd)].epoll.?);
    try std.testing.expect(vf.fd_table.slots[@intCast(epfd)].epoll.? != fdt.slots[@intCast(epfd)].epoll.?);

    // vfork TIOCSWINSZ / TCSETS on inherited non-PTY fd 0 (pty_index == 0) must not touch parent proc.tty_*.
    const saved_termios = proc.tty_termios;
    const zero_termios: LinuxKernelTermios = .{};
    try std.testing.expect(proc.memWriteBytes(0x41_0100, std.mem.asBytes(&zero_termios)));
    const vf_ws = LinuxWinsize{ .ws_row = 12, .ws_col = 40 };
    try std.testing.expect(proc.memWriteBytes(0x41_0140, std.mem.asBytes(&vf_ws)));
    try std.testing.expectEqual(@as(i64, 0), sysIoctl(proc, &thr, &vf.fd_table, 0, 0x5402, 0x41_0100));
    try std.testing.expectEqual(@as(i64, 0), sysIoctl(proc, &thr, &vf.fd_table, 0, 0x5414, 0x41_0140));
    try std.testing.expectEqual(@as(u16, 24), proc.tty_rows.load(.acquire));
    try std.testing.expectEqual(@as(u16, 80), proc.tty_cols.load(.acquire));
    try std.testing.expectEqual(saved_termios.c_lflag, proc.tty_termios.c_lflag);

    try std.testing.expectEqual(@as(i64, 0), sysDup3(&vf.fd_table, pts_fd, 0, 0));
    try std.testing.expectEqual(@as(i64, 1), sysDup3(&vf.fd_table, pts_fd, 1, 0));
    try std.testing.expectEqual(@as(i64, 2), sysDup3(&vf.fd_table, pts_fd, 2, 0));
    vf.fd_table.lock.lock();
    vf.fd_table.closeSlotLocked(@intCast(pts_fd));
    vf.fd_table.lock.unlock();

    // Exercise SYS.close_range validation + CLOSE_RANGE_CLOEXEC (flag 0x4).
    try std.testing.expectEqual(-LinuxErr.EINVAL, dispatchSyscall(proc, &thr, SYS.close_range, 5, 3, 0, 0, 0, 0));
    try std.testing.expectEqual(-LinuxErr.EINVAL, dispatchSyscall(proc, &thr, SYS.close_range, 3, 10, 0x8, 0, 0, 0));
    try std.testing.expectEqual(@as(i64, 0), dispatchSyscall(proc, &thr, SYS.close_range, 3, 1000, 0x4, 0, 0, 0));
    try std.testing.expect(vf.fd_table.slots[@intCast(dup_epfd)].kind == .epoll);
    try std.testing.expect(vf.fd_table.slots[@intCast(dup_epfd)].cloexec);

    // Sweep CLOEXEC descriptors (as sysExecve does) and then closeAll() as vfork teardown does.
    vf.fd_table.lock.lock();
    for (&vf.fd_table.slots, 0..) |*s, idx| {
        if (s.kind != .empty and s.cloexec) vf.fd_table.closeSlotLocked(idx);
    }
    vf.fd_table.lock.unlock();
    vf.fd_table.closeAll();
    thr.vfork_state = null;

    // 4. Parent epoll MUST still have fd 0 registered and wake cleanly on both epfd and dup_epfd!
    try std.testing.expectEqual(@as(usize, 1), fdt.slots[@intCast(epfd)].epoll.?.count);
    try std.testing.expectEqual(@as(i32, 0), fdt.slots[@intCast(epfd)].epoll.?.watches[0].guest_fd);
    const ch = [1]u8{'y'};
    try std.testing.expectEqual(@as(isize, 1), host_c.write(stdin_pipe[1], &ch, 1));

    var out_ev: [2]LinuxEpollEventArm64 = @splat(.{});
    try std.testing.expectEqual(@as(i64, 1), sysEpollPwait(proc, fdt, epfd, 0x41_0200, 2, 0));
    try std.testing.expect(proc.memReadBytes(0x41_0200, std.mem.asBytes(&out_ev[0])));
    try std.testing.expectEqual(@as(u64, 0xAA00), out_ev[0].data);
    try std.testing.expect((out_ev[0].events & 0x001) != 0);

    try std.testing.expectEqual(@as(i64, 1), sysEpollPwait(proc, fdt, dup_epfd, 0x41_0220, 2, 0));
    try std.testing.expect(proc.memReadBytes(0x41_0220, std.mem.asBytes(&out_ev[1])));
    try std.testing.expectEqual(@as(u64, 0xAA00), out_ev[1].data);
}
