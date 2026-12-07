//! Cross-platform (macOS POSIX + Windows Win32/MSVCRT) filesystem, directory iteration,
//! file metadata (`stat`), and atomic file copy utilities (`src/platform/fs_util.zig`).
//!
//! Retains native macOS BSD `dirent`/`opendir`/`readdir`/`stat` C-ABI declarations,
//! `SF_DATALESS` iCloud Drive handling, and `_NSGetExecutablePath` on macOS builds,
//! while providing Win32/MSVCRT equivalents when cross-compiling for Windows.

const std = @import("std");
const builtin = @import("builtin");

pub const is_macos = (builtin.os.tag == .macos);
pub const is_ios = (builtin.os.tag == .ios);
pub const is_windows = (builtin.os.tag == .windows);
pub const is_android = (builtin.os.tag == .linux) and (builtin.abi == .android or builtin.abi == .androideabi);
pub const is_linux = (builtin.os.tag == .linux);
pub const is_wasm = builtin.cpu.arch.isWasm();
pub const is_wasi = (builtin.os.tag == .wasi);
pub const is_emscripten = (builtin.os.tag == .emscripten);

pub const SharedLibExt = if (is_windows) ".dll" else if (is_linux) ".so" else ".dylib";
pub const DefaultAppLibPath: [:0]const u8 = if (is_windows)
    "zig-out/bin/editor_app.dll"
else if (is_linux)
    "zig-out/lib/libeditor_app.so"
else
    "zig-out/lib/libeditor_app.dylib";

pub const dirent = extern struct {
    d_ino: u64 = 0,
    d_seekoff: u64 = 0,
    d_reclen: u16 = 0,
    d_namlen: u16 = 0,
    d_type: u8 = 0,
    d_name: [1024]u8 = @splat(0),
};

const LinuxDirent = extern struct {
    d_ino: u64 = 0,
    d_off: i64 = 0,
    d_reclen: u16 = 0,
    d_type: u8 = 0,
    d_name: [256]u8 = @splat(0),
};
const WasiDirent = extern struct {
    d_ino: u64 = 0,
    d_type: u8 = 0,
    d_name: [1]u8 = .{0},
};
var g_linux_entry: dirent = .{};

pub const DT_DIR: u8 = 4;
pub const DT_REG: u8 = 8;
pub const DT_LNK: u8 = 10;

const posix_c = struct {
    pub const PosixDIR = opaque {};
    extern "c" fn opendir(name: [*:0]const u8) ?*PosixDIR;
    extern "c" fn readdir(dirp: *PosixDIR) ?*dirent;
    extern "c" fn readdir64(dirp: *PosixDIR) ?*LinuxDirent;
    extern "c" fn closedir(dirp: *PosixDIR) c_int;
    extern "c" fn mkdir(path: [*:0]const u8, mode: u16) c_int;
    extern "c" fn unlink(path: [*:0]const u8) c_int;
    extern "c" fn rmdir(path: [*:0]const u8) c_int;
    extern "c" fn chdir(path: [*:0]const u8) c_int;
    extern "c" fn realpath(file_name: [*:0]const u8, resolved_name: ?[*]u8) ?[*:0]u8;
    extern "c" fn rename(old: [*:0]const u8, new: [*:0]const u8) c_int;
    extern "c" fn getcwd(buf: [*]u8, size: usize) ?[*]u8;
    extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
    extern "c" fn _NSGetExecutablePath(buf: [*]u8, bufsize: *u32) c_int;
    extern "c" fn readlink(path: [*:0]const u8, buf: [*]u8, bufsiz: usize) isize;
    extern "c" fn fileno(stream: *std.c.FILE) c_int;
    extern "c" fn fsync(fd: c_int) c_int;
    extern "c" fn creat(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    extern "c" fn fork() c_int;
    extern "c" fn popen(command: [*:0]const u8, mode: [*:0]const u8) ?*std.c.FILE;
    extern "c" fn pclose(stream: *std.c.FILE) c_int;
    extern "c" fn access(path: [*:0]const u8, amode: c_int) c_int;
    extern "c" fn pipe(fds: *[2]c_int) c_int;
    extern "c" fn dup2(oldfd: c_int, newfd: c_int) c_int;
    extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
    extern "c" fn waitpid(pid: c_int, status: *c_int, options: c_int) c_int;
};

const win32_c = struct {
    pub const INVALID_HANDLE_VALUE: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    pub const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;
    pub const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
    pub const MOVEFILE_REPLACE_EXISTING: u32 = 0x1;

    pub const FILETIME = extern struct {
        dwLowDateTime: u32 = 0,
        dwHighDateTime: u32 = 0,
    };

    pub const WIN32_FIND_DATAA = extern struct {
        dwFileAttributes: u32 = 0,
        ftCreationTime: FILETIME = .{},
        ftLastAccessTime: FILETIME = .{},
        ftLastWriteTime: FILETIME = .{},
        nFileSizeHigh: u32 = 0,
        nFileSizeLow: u32 = 0,
        dwReserved0: u32 = 0,
        dwReserved1: u32 = 0,
        cFileName: [260]u8 = @splat(0),
        cAlternateFileName: [14]u8 = @splat(0),
    };

    pub const WIN32_FILE_ATTRIBUTE_DATA = extern struct {
        dwFileAttributes: u32 = 0,
        ftCreationTime: FILETIME = .{},
        ftLastAccessTime: FILETIME = .{},
        ftLastWriteTime: FILETIME = .{},
        nFileSizeHigh: u32 = 0,
        nFileSizeLow: u32 = 0,
    };

    pub const WinDirState = struct {
        handle: ?*anyopaque = null,
        first_pending: bool = true,
        find_data: WIN32_FIND_DATAA = .{},
        entry: dirent = .{},
    };

    extern "kernel32" fn FindFirstFileA(lpFileName: [*:0]const u8, lpFindFileData: *WIN32_FIND_DATAA) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn FindNextFileA(hFindFile: *anyopaque, lpFindFileData: *WIN32_FIND_DATAA) callconv(.winapi) c_int;
    extern "kernel32" fn FindClose(hFindFile: *anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn GetFileAttributesExA(lpFileName: [*:0]const u8, fInfoLevelId: c_int, lpFileInformation: *WIN32_FILE_ATTRIBUTE_DATA) callconv(.winapi) c_int;
    extern "kernel32" fn GetModuleFileNameA(hModule: ?*anyopaque, lpFilename: [*]u8, nSize: u32) callconv(.winapi) u32;
    extern "kernel32" fn MoveFileExA(lpExistingFileName: [*:0]const u8, lpNewFileName: [*:0]const u8, dwFlags: u32) callconv(.winapi) c_int;

    pub const HANDLE_FLAG_INHERIT: u32 = 0x00000001;
    pub const STARTF_USESTDHANDLES: u32 = 0x00000100;
    pub const CREATE_NO_WINDOW: u32 = 0x08000000;

    pub const SECURITY_ATTRIBUTES = extern struct {
        nLength: u32 = @sizeOf(SECURITY_ATTRIBUTES),
        lpSecurityDescriptor: ?*anyopaque = null,
        bInheritHandle: c_int = 1,
    };

    pub const STARTUPINFOA = extern struct {
        cb: u32 = @sizeOf(STARTUPINFOA),
        lpReserved: ?[*:0]u8 = null,
        lpDesktop: ?[*:0]u8 = null,
        lpTitle: ?[*:0]u8 = null,
        dwX: u32 = 0,
        dwY: u32 = 0,
        dwXSize: u32 = 0,
        dwYSize: u32 = 0,
        dwXCountChars: u32 = 0,
        dwYCountChars: u32 = 0,
        dwFillAttribute: u32 = 0,
        dwFlags: u32 = 0,
        wShowWindow: u16 = 0,
        cbReserved2: u16 = 0,
        lpReserved2: ?*u8 = null,
        hStdInput: ?*anyopaque = null,
        hStdOutput: ?*anyopaque = null,
        hStdError: ?*anyopaque = null,
    };

    pub const PROCESS_INFORMATION = extern struct {
        hProcess: ?*anyopaque = null,
        hThread: ?*anyopaque = null,
        dwProcessId: u32 = 0,
        dwThreadId: u32 = 0,
    };

    extern "kernel32" fn CreatePipe(hReadPipe: *?*anyopaque, hWritePipe: *?*anyopaque, lpPipeAttributes: *const SECURITY_ATTRIBUTES, nSize: u32) callconv(.winapi) c_int;
    extern "kernel32" fn SetHandleInformation(hObject: *anyopaque, dwMask: u32, dwFlags: u32) callconv(.winapi) c_int;
    extern "kernel32" fn CreateProcessA(
        lpApplicationName: ?[*:0]const u8,
        lpCommandLine: [*:0]u8,
        lpProcessAttributes: ?*anyopaque,
        lpThreadAttributes: ?*anyopaque,
        bInheritHandles: c_int,
        dwCreationFlags: u32,
        lpEnvironment: ?*anyopaque,
        lpCurrentDirectory: ?[*:0]const u8,
        lpStartupInfo: *const STARTUPINFOA,
        lpProcessInformation: *PROCESS_INFORMATION,
    ) callconv(.winapi) c_int;
    extern "kernel32" fn WaitForSingleObject(hHandle: *anyopaque, dwMilliseconds: u32) callconv(.winapi) u32;
    extern "kernel32" fn GetExitCodeProcess(hProcess: *anyopaque, lpExitCode: *u32) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(hObject: *anyopaque) callconv(.winapi) c_int;

    extern "c" fn _mkdir(path: [*:0]const u8) c_int;
    extern "c" fn _unlink(path: [*:0]const u8) c_int;
    extern "c" fn _rmdir(path: [*:0]const u8) c_int;
    extern "c" fn _chdir(path: [*:0]const u8) c_int;
    extern "c" fn _fullpath(absPath: ?[*]u8, relPath: [*:0]const u8, maxLength: usize) ?[*:0]u8;
    extern "c" fn _getcwd(buf: [*]u8, size: c_int) ?[*]u8;
    extern "c" fn _fileno(stream: *std.c.FILE) c_int;
    extern "c" fn _commit(fd: c_int) c_int;
    extern "c" fn _open_osfhandle(osfhandle: isize, flags: c_int) c_int;
    extern "c" fn _fdopen(fd: c_int, mode: [*:0]const u8) ?*std.c.FILE;
    extern "c" fn _open(filename: [*:0]const u8, oflag: c_int, pmode: c_int) c_int;
    extern "c" fn _read(fd: c_int, buffer: [*]u8, count: c_uint) c_int;
    extern "c" fn _write(fd: c_int, buffer: [*]const u8, count: c_uint) c_int;
    extern "c" fn _close(fd: c_int) c_int;
    extern "c" fn _popen(command: [*:0]const u8, mode: [*:0]const u8) ?*std.c.FILE;
    extern "c" fn _pclose(stream: *std.c.FILE) c_int;
    extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

    pub const WinPopenEntry = struct {
        fp: ?*std.c.FILE = null,
        proc: ?*anyopaque = null,
    };
    pub var popen_table: [16]WinPopenEntry = @splat(.{});

    fn filetimeToUnixNs(ft: FILETIME) i128 {
        const ticks: u64 = (@as(u64, ft.dwHighDateTime) << 32) | @as(u64, ft.dwLowDateTime);
        const epoch_diff: u64 = 116444736000000000;
        if (ticks <= epoch_diff) return 0;
        return @as(i128, @intCast(ticks - epoch_diff)) * 100;
    }
};

pub const DIR = opaque {};

pub fn opendir(name: [*:0]const u8) ?*DIR {
    if (comptime is_windows) {
        const name_slice = std.mem.sliceTo(name, 0);
        if (name_slice.len == 0 or name_slice.len >= 490) return null;
        var pat_buf: [512:0]u8 = @splat(0);
        @memcpy(pat_buf[0..name_slice.len], name_slice);
        var plen = name_slice.len;
        if (pat_buf[plen - 1] != '/' and pat_buf[plen - 1] != '\\') {
            pat_buf[plen] = '\\';
            plen += 1;
        }
        pat_buf[plen] = '*';
        pat_buf[plen + 1] = 0;

        const st = std.heap.c_allocator.create(win32_c.WinDirState) catch return null;
        st.* = .{};
        const h = win32_c.FindFirstFileA(&pat_buf, &st.find_data);
        if (h == null or h == win32_c.INVALID_HANDLE_VALUE) {
            std.heap.c_allocator.destroy(st);
            return null;
        }
        st.handle = h;
        st.first_pending = true;
        return @ptrCast(st);
    } else {
        return @ptrCast(posix_c.opendir(name));
    }
}

pub fn readdir(dirp: *DIR) ?*dirent {
    if (comptime is_windows) {
        const st: *win32_c.WinDirState = @ptrCast(@alignCast(dirp));
        const h = st.handle orelse return null;
        if (st.first_pending) {
            st.first_pending = false;
        } else {
            if (win32_c.FindNextFileA(h, &st.find_data) == 0) return null;
        }
        st.entry = .{};
        const cname = std.mem.sliceTo(st.find_data.cFileName[0..], 0);
        const nlen = @min(cname.len, st.entry.d_name.len - 1);
        @memcpy(st.entry.d_name[0..nlen], cname[0..nlen]);
        st.entry.d_name[nlen] = 0;
        st.entry.d_namlen = @intCast(nlen);
        if ((st.find_data.dwFileAttributes & win32_c.FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
            st.entry.d_type = DT_LNK;
        } else if ((st.find_data.dwFileAttributes & win32_c.FILE_ATTRIBUTE_DIRECTORY) != 0) {
            st.entry.d_type = DT_DIR;
        } else {
            st.entry.d_type = DT_REG;
        }
        return &st.entry;
    } else if (comptime is_wasi) {
        const w = struct {
            extern "c" fn readdir(dirp: *anyopaque) callconv(.c) ?*WasiDirent;
        };
        const raw = w.readdir(@ptrCast(dirp)) orelse return null;
        const name_ptr: [*:0]const u8 = @ptrCast(&raw.d_name);
        const name = std.mem.sliceTo(name_ptr, 0);
        const copy_len = @min(name.len, g_linux_entry.d_name.len - 1);
        g_linux_entry = .{};
        g_linux_entry.d_ino = @intCast(raw.d_ino);
        g_linux_entry.d_namlen = @intCast(copy_len);
        g_linux_entry.d_type = raw.d_type;
        @memcpy(g_linux_entry.d_name[0..copy_len], name[0..copy_len]);
        g_linux_entry.d_name[copy_len] = 0;
        return &g_linux_entry;
    } else if (comptime is_linux) {
        const raw = posix_c.readdir64(@ptrCast(dirp)) orelse return null;
        g_linux_entry = .{
            .d_ino = raw.d_ino,
            .d_reclen = raw.d_reclen,
            .d_type = raw.d_type,
        };
        const cname = std.mem.sliceTo(raw.d_name[0..], 0);
        const nlen = @min(cname.len, g_linux_entry.d_name.len - 1);
        @memcpy(g_linux_entry.d_name[0..nlen], cname[0..nlen]);
        g_linux_entry.d_name[nlen] = 0;
        g_linux_entry.d_namlen = @intCast(nlen);
        return &g_linux_entry;
    } else {
        return posix_c.readdir(@ptrCast(dirp));
    }
}

pub fn direntName(ent: *const dirent) []const u8 {
    return ent.d_name[0..ent.d_namlen];
}

pub fn closedir(dirp: *DIR) c_int {
    if (comptime is_windows) {
        const st: *win32_c.WinDirState = @ptrCast(@alignCast(dirp));
        if (st.handle) |h| {
            _ = win32_c.FindClose(h);
        }
        std.heap.c_allocator.destroy(st);
        return 0;
    } else {
        return posix_c.closedir(@ptrCast(dirp));
    }
}

pub fn mkdir(path: [*:0]const u8, mode: u16) c_int {
    if (comptime is_windows) {
        return win32_c._mkdir(path);
    } else {
        return posix_c.mkdir(path, mode);
    }
}

pub fn unlink(path: [*:0]const u8) c_int {
    if (comptime is_windows) {
        return win32_c._unlink(path);
    } else {
        return posix_c.unlink(path);
    }
}

pub fn rmdir(path: [*:0]const u8) c_int {
    if (comptime is_windows) {
        return win32_c._rmdir(path);
    } else {
        return posix_c.rmdir(path);
    }
}

pub fn chdir(path: [*:0]const u8) c_int {
    if (comptime is_windows) {
        return win32_c._chdir(path);
    } else {
        return posix_c.chdir(path);
    }
}

pub fn realpath(file_name: [*:0]const u8, resolved_name: ?[*]u8) ?[*:0]u8 {
    if (comptime is_wasm) {
        const out_buf = resolved_name orelse return null;
        if (!pathExistsOnDisk(file_name)) return null;
        const src = std.mem.sliceTo(file_name, 0);
        const copy_len = @min(src.len, 1023);
        if (copy_len > 0) @memcpy(out_buf[0..copy_len], src[0..copy_len]);
        out_buf[copy_len] = 0;
        return @ptrCast(out_buf);
    }
    if (comptime is_windows) {
        var attr: win32_c.WIN32_FILE_ATTRIBUTE_DATA = .{};
        if (win32_c.GetFileAttributesExA(file_name, 0, &attr) == 0) return null;
        const res = win32_c._fullpath(resolved_name, file_name, 1024) orelse return null;
        // Normalize backslashes to forward slashes for internal editor path consistency
        var i: usize = 0;
        while (res[i] != 0 and i < 1024) : (i += 1) {
            if (res[i] == '\\') res[i] = '/';
        }
        while (i > 3 and res[i - 1] == '/') {
            i -= 1;
            res[i] = 0;
        }
        return res;
    } else {
        return posix_c.realpath(file_name, resolved_name);
    }
}

pub fn rename(old: [*:0]const u8, new: [*:0]const u8) c_int {
    if (comptime is_windows) {
        return if (win32_c.MoveFileExA(old, new, win32_c.MOVEFILE_REPLACE_EXISTING) != 0) 0 else -1;
    } else {
        return posix_c.rename(old, new);
    }
}

pub fn getcwd(buf: [*]u8, size: usize) ?[*:0]u8 {
    if (comptime is_windows) {
        const ptr = win32_c._getcwd(buf, @intCast(@min(size, 32767))) orelse return null;
        var i: usize = 0;
        while (ptr[i] != 0 and i < size) : (i += 1) {
            if (ptr[i] == '\\') ptr[i] = '/';
        }
        return @ptrCast(ptr);
    } else {
        const ptr = posix_c.getcwd(buf, size) orelse return null;
        return @ptrCast(ptr);
    }
}

pub fn getenv(name: [*:0]const u8) ?[*:0]const u8 {
    if (comptime is_windows) {
        if (win32_c.getenv(name)) |v| return v;
        if (std.mem.eql(u8, std.mem.sliceTo(name, 0), "HOME")) {
            return win32_c.getenv("USERPROFILE");
        }
        return null;
    } else {
        return posix_c.getenv(name);
    }
}

pub fn _NSGetExecutablePath(buf: [*]u8, bufsize: *u32) c_int {
    if (comptime is_macos) {
        return posix_c._NSGetExecutablePath(buf, bufsize);
    } else if (comptime is_windows) {
        const len = win32_c.GetModuleFileNameA(null, buf, bufsize.*);
        if (len == 0 or len >= bufsize.*) return -1;
        var i: usize = 0;
        while (i < len) : (i += 1) {
            if (buf[i] == '\\') buf[i] = '/';
        }
        buf[len] = 0;
        bufsize.* = len;
        return 0;
    } else if (comptime is_linux) {
        if (bufsize.* <= 1) return -1;
        const n = posix_c.readlink("/proc/self/exe", buf, bufsize.* - 1);
        if (n <= 0) return -1;
        const ulen: usize = @intCast(n);
        buf[ulen] = 0;
        bufsize.* = @intCast(ulen);
        return 0;
    } else {
        return -1;
    }
}

pub fn fileno(stream: *std.c.FILE) c_int {
    if (comptime is_windows) {
        return win32_c._fileno(stream);
    } else {
        return posix_c.fileno(stream);
    }
}

pub fn fsync(fd: c_int) c_int {
    if (comptime is_windows) {
        return win32_c._commit(fd);
    } else {
        return posix_c.fsync(fd);
    }
}

/// Opens or creates `path` for write-only truncated output without heap allocations or variadic `open`.
/// Safe to invoke from background watchdogs and POSIX signal handlers.
pub fn openWriteTruncRaw(path: [*:0]const u8) c_int {
    if (comptime is_windows) {
        // _O_WRONLY (0x0001) | _O_CREAT (0x0100) | _O_TRUNC (0x0200) | _O_BINARY (0x8000)
        return win32_c._open(path, 0x8301, 0x0180);
    } else {
        return posix_c.creat(path, 0o644);
    }
}

/// Writes the full `bytes` slice to raw file descriptor `fd`, retrying partial writes and EINTR.
pub fn writeAllRaw(fd: c_int, bytes: []const u8) bool {
    if (fd < 0) return false;
    var offset: usize = 0;
    while (offset < bytes.len) {
        if (comptime is_windows) {
            const chunk_len: c_uint = @intCast(@min(bytes.len - offset, @as(usize, 0x4000_0000)));
            const rc = win32_c._write(fd, bytes[offset..].ptr, chunk_len);
            if (rc <= 0) return false;
            offset += @intCast(rc);
        } else {
            const rc = std.c.write(fd, bytes[offset..].ptr, bytes.len - offset);
            if (rc > 0) {
                offset += @intCast(rc);
            } else if (rc == 0) {
                return false;
            } else {
                const err = std.posix.errno(rc);
                if (err == .INTR) continue;
                return false;
            }
        }
    }
    return true;
}

/// Closes raw file descriptor `fd` if valid (`fd >= 0`).
pub fn closeRaw(fd: c_int) void {
    if (fd < 0) return;
    if (comptime is_windows) {
        _ = win32_c._close(fd);
    } else {
        _ = std.c.close(fd);
    }
}

/// Reads up to `dst.len` bytes from raw file descriptor `fd`, retrying `EINTR` until EOF or buffer full.
pub fn readFdBounded(fd: c_int, dst: []u8) usize {
    if (comptime is_wasm) return 0;
    if (fd < 0 or dst.len == 0) return 0;
    var total: usize = 0;
    while (total < dst.len) {
        if (comptime is_windows) {
            const chunk: c_uint = @intCast(@min(dst.len - total, @as(usize, 0x4000_0000)));
            const rc = win32_c._read(fd, dst.ptr + total, chunk);
            if (rc <= 0) break;
            total += @intCast(rc);
        } else {
            const rc = std.c.read(fd, dst.ptr + total, dst.len - total);
            if (rc > 0) {
                total += @intCast(rc);
            } else if (rc == 0) {
                break;
            } else {
                if (std.posix.errno(rc) == .INTR) continue;
                break;
            }
        }
    }
    return total;
}

/// Owned output and exit status captured from `runArgvCapture`.
pub const CommandOutput = struct {
    data: []u8,
    exit_code: i32,

    pub fn deinit(self: CommandOutput, allocator: std.mem.Allocator) void {
        allocator.free(self.data);
    }
};

/// Executes `argv` directly via `pipe`/`fork`/`execvp` (no shell interpretation) inside `cwd`,
/// capturing combined stdout+stderr up to `max_bytes`.
pub fn runArgvCapture(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    argv: []const []const u8,
    max_bytes: usize,
) ?CommandOutput {
    if (comptime (is_windows or is_ios or is_android or is_wasm)) return null;
    if (argv.len == 0 or argv.len > 64 or argv[0].len == 0) return null;

    var z_args: [64][]u8 = undefined;
    var z_count: usize = 0;
    defer for (z_args[0..z_count]) |item| allocator.free(item);

    var c_argv: [65:null]?[*:0]const u8 = @splat(null);
    for (argv, 0..) |arg, idx| {
        const z = allocator.alloc(u8, arg.len + 1) catch return null;
        @memcpy(z[0..arg.len], arg);
        z[arg.len] = 0;
        z_args[idx] = z;
        z_count = idx + 1;
        c_argv[idx] = @ptrCast(z.ptr);
    }

    var fds: [2]c_int = .{ -1, -1 };
    if (posix_c.pipe(&fds) != 0) return null;

    const pid = posix_c.fork();
    if (pid < 0) {
        _ = std.c.close(fds[0]);
        _ = std.c.close(fds[1]);
        return null;
    }

    if (pid == 0) {
        _ = std.c.close(fds[0]);
        _ = posix_c.dup2(fds[1], 1);
        _ = posix_c.dup2(fds[1], 2);
        _ = std.c.close(fds[1]);

        if (cwd.len > 0 and cwd.len < 1020) {
            var cwd_z: [1024:0]u8 = @splat(0);
            @memcpy(cwd_z[0..cwd.len], cwd);
            _ = posix_c.chdir(&cwd_z);
        }

        _ = posix_c.execvp(c_argv[0].?, &c_argv);
        std.c._exit(127);
    }

    _ = std.c.close(fds[1]);

    var list = std.ArrayList(u8).empty;
    var tmp: [4096]u8 = undefined;
    while (list.items.len < max_bytes) {
        const to_read = @min(tmp.len, max_bytes - list.items.len);
        const rc = std.c.read(fds[0], &tmp, to_read);
        if (rc > 0) {
            const count: usize = @intCast(rc);
            list.appendSlice(allocator, tmp[0..count]) catch break;
        } else if (rc == 0) {
            break;
        } else {
            if (std.posix.errno(rc) == .INTR) continue;
            break;
        }
    }
    _ = std.c.close(fds[0]);

    var raw_status: c_int = 0;
    _ = posix_c.waitpid(pid, &raw_status, 0);
    const exit_code: i32 = @intCast((raw_status >> 8) & 0xff);

    const owned = list.toOwnedSlice(allocator) catch {
        list.deinit(allocator);
        return null;
    };
    return .{ .data = owned, .exit_code = exit_code };
}

/// Atomically-safe zero-allocation truncated raw write of `bytes` to `path`, including `fsync`.
pub fn writeRawFileZ(path: [*:0]const u8, bytes: []const u8) bool {
    const fd = openWriteTruncRaw(path);
    if (fd < 0) return false;
    const ok = writeAllRaw(fd, bytes);
    _ = fsync(fd);
    closeRaw(fd);
    return ok;
}

pub fn popen(command: [*:0]const u8, mode: [*:0]const u8) ?*std.c.FILE {
    if (comptime (is_ios or is_android or is_wasm)) return null;
    if (comptime is_windows) {
        const cmd_slice = std.mem.sliceTo(command, 0);
        const mode_slice = std.mem.sliceTo(mode, 0);
        const is_write = (mode_slice.len > 0 and mode_slice[0] == 'w');

        var sa = win32_c.SECURITY_ATTRIBUTES{};
        var rd_h: ?*anyopaque = null;
        var wr_h: ?*anyopaque = null;
        if (win32_c.CreatePipe(&rd_h, &wr_h, &sa, 0) == 0) return null;

        if (is_write) {
            _ = win32_c.SetHandleInformation(wr_h.?, win32_c.HANDLE_FLAG_INHERIT, 0);
        } else {
            _ = win32_c.SetHandleInformation(rd_h.?, win32_c.HANDLE_FLAG_INHERIT, 0);
        }

        var cmd_line: [1024:0]u8 = @splat(0);
        const full = std.fmt.bufPrint(&cmd_line, "cmd.exe /C {s}", .{cmd_slice}) catch {
            _ = win32_c.CloseHandle(rd_h.?);
            _ = win32_c.CloseHandle(wr_h.?);
            return null;
        };
        cmd_line[full.len] = 0;

        var si = win32_c.STARTUPINFOA{
            .dwFlags = win32_c.STARTF_USESTDHANDLES,
            .hStdInput = if (is_write) rd_h else null,
            .hStdOutput = if (is_write) null else wr_h,
            .hStdError = null,
        };
        var pi = win32_c.PROCESS_INFORMATION{};
        const ok = win32_c.CreateProcessA(
            null,
            &cmd_line,
            null,
            null,
            1,
            win32_c.CREATE_NO_WINDOW,
            null,
            null,
            &si,
            &pi,
        );
        if (is_write) {
            _ = win32_c.CloseHandle(rd_h.?);
        } else {
            _ = win32_c.CloseHandle(wr_h.?);
        }
        if (ok == 0) {
            _ = win32_c.CloseHandle(if (is_write) wr_h.? else rd_h.?);
            return null;
        }
        if (pi.hThread) |th| _ = win32_c.CloseHandle(th);

        const parent_h = if (is_write) wr_h.? else rd_h.?;
        const fd = win32_c._open_osfhandle(@intCast(@intFromPtr(parent_h)), 0);
        if (fd < 0) {
            _ = win32_c.CloseHandle(parent_h);
            if (pi.hProcess) |ph| _ = win32_c.CloseHandle(ph);
            return null;
        }
        const fp = win32_c._fdopen(fd, if (is_write) "wb" else "rb") orelse {
            _ = win32_c._close(fd);
            if (pi.hProcess) |ph| _ = win32_c.CloseHandle(ph);
            return null;
        };
        var stored = false;
        for (&win32_c.popen_table) |*slot| {
            if (slot.fp == null) {
                slot.fp = fp;
                slot.proc = pi.hProcess;
                stored = true;
                break;
            }
        }
        if (!stored) {
            if (pi.hProcess) |ph| _ = win32_c.CloseHandle(ph);
        }
        return fp;
    } else {
        return posix_c.popen(command, mode);
    }
}

pub fn pclose(stream: *std.c.FILE) c_int {
    if (comptime (is_ios or is_android or is_wasm)) return -1;
    if (comptime is_windows) {
        var proc_h: ?*anyopaque = null;
        for (&win32_c.popen_table) |*slot| {
            if (slot.fp == stream) {
                proc_h = slot.proc;
                slot.fp = null;
                slot.proc = null;
                break;
            }
        }
        _ = std.c.fclose(stream);
        if (proc_h) |ph| {
            _ = win32_c.WaitForSingleObject(ph, 5000);
            var exit_code: u32 = 0;
            _ = win32_c.GetExitCodeProcess(ph, &exit_code);
            _ = win32_c.CloseHandle(ph);
            return @intCast(exit_code);
        }
        return 0;
    } else {
        return posix_c.pclose(stream);
    }
}

pub fn monotonicMs() i64 {
    if (comptime is_wasi) {
        var ts: std.os.wasi.timestamp_t = 0;
        if (std.os.wasi.clock_time_get(.MONOTONIC, 1_000_000, &ts) == .SUCCESS) {
            return @intCast(ts / 1_000_000);
        }
        return 0;
    } else if (comptime is_emscripten) {
        const em = struct {
            extern "c" fn emscripten_get_now() callconv(.c) f64;
        };
        return @intFromFloat(em.emscripten_get_now());
    } else {
        return std.Io.Clock.awake.now(std.Options.debug_io).toMilliseconds();
    }
}

var win_temp_dir_buf: [256]u8 = @splat(0);

pub fn tempDirPath() []const u8 {
    if (comptime is_windows) {
        const raw = if (win32_c.getenv("TEMP")) |t|
            std.mem.sliceTo(t, 0)
        else if (win32_c.getenv("TMP")) |t|
            std.mem.sliceTo(t, 0)
        else
            return ".";
        const n = @min(raw.len, win_temp_dir_buf.len);
        for (raw[0..n], 0..) |ch, i| {
            win_temp_dir_buf[i] = if (ch == '\\') '/' else ch;
        }
        var clean = win_temp_dir_buf[0..n];
        while (clean.len > 1 and clean[clean.len - 1] == '/') {
            clean = clean[0 .. clean.len - 1];
        }
        return clean;
    } else {
        return "/tmp";
    }
}

/// macOS BSD file flag (`<sys/stat.h>`) indicating an APFS / FileProvider dataless inode
/// whose payload is stored in iCloud Drive and not yet materialized on local storage.
pub const SF_DATALESS: u32 = 0x40000000;

var g_inflight_downloads: [8]u64 = @splat(0);
var g_inflight_slot: usize = 0;

/// Returns `true` if `path_z` has the macOS FileProvider / iCloud Drive `SF_DATALESS`
/// (`0x40000000`) flag set on its inode, meaning synchronous `open`/`read` calls on the
/// UI thread would block inside the kernel waiting for network download.
pub fn isDatalessFileOnDisk(path_z: [*:0]const u8) bool {
    if (comptime !is_macos) return false;
    var st: std.c.Stat = undefined;
    if (std.c.stat(path_z, &st) == 0) {
        return (st.flags & SF_DATALESS) != 0;
    }
    return false;
}

/// Slice wrapper around `isDatalessFileOnDisk`.
pub fn isDatalessSliceOnDisk(path: []const u8) bool {
    if (path.len == 0 or path.len >= 511) return false;
    var path_z: [512:0]u8 = @splat(0);
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    return isDatalessFileOnDisk(&path_z);
}

/// Triggers an asynchronous, non-blocking background materialization of a macOS `SF_DATALESS`
/// iCloud file using a double-forked helper process (reaped immediately so zero zombie
/// processes are left behind). Deduplicates requests per path+ctime.
pub fn triggerAsyncICloudDownload(path_z: [*:0]const u8) void {
    if (comptime !is_macos) return;
    var st: std.c.Stat = undefined;
    if (std.c.stat(path_z, &st) != 0) return;
    if ((st.flags & SF_DATALESS) == 0) return;

    const path_slice = std.mem.sliceTo(path_z, 0);
    var h = std.hash.Wyhash.init(0xD47A_1E55_1C10_0D01);
    h.update(path_slice);
    const ino: u64 = @intCast(st.ino);
    h.update(std.mem.asBytes(&ino));
    const key = h.final() | 1;

    for (g_inflight_downloads) |existing| {
        if (existing == key) return;
    }
    g_inflight_downloads[g_inflight_slot % g_inflight_downloads.len] = key;
    g_inflight_slot +%= 1;

    const pid1 = posix_c.fork();
    if (pid1 < 0) return;
    if (pid1 == 0) {
        const pid2 = posix_c.fork();
        if (pid2 == 0) {
            if (std.c.fopen(path_z, "rb")) |fp| {
                var byte_buf: [1]u8 = undefined;
                _ = std.c.fread(&byte_buf, 1, 1, fp);
                _ = std.c.fclose(fp);
            }
        }
        std.c._exit(0);
    }
    _ = std.c.waitpid(pid1, null, 0);
}

/// Slice wrapper around `triggerAsyncICloudDownload`.
pub fn triggerAsyncICloudDownloadSlice(path: []const u8) void {
    if (path.len == 0 or path.len >= 511) return;
    var path_z: [512:0]u8 = @splat(0);
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    triggerAsyncICloudDownload(&path_z);
}

/// Returns `true` if `path_z` exists on disk (file or directory).
pub fn pathExistsOnDisk(path_z: [*:0]const u8) bool {
    if (comptime is_windows) {
        var attr: win32_c.WIN32_FILE_ATTRIBUTE_DATA = .{};
        return win32_c.GetFileAttributesExA(path_z, 0, &attr) != 0;
    } else if (comptime is_linux) {
        var stx: std.os.linux.Statx = undefined;
        return std.os.linux.statx(std.os.linux.AT.FDCWD, path_z, 0, @bitCast(@as(u32, 0x07ff)), &stx) == 0;
    } else {
        var st: std.c.Stat = undefined;
        return std.c.stat(path_z, &st) == 0;
    }
}

/// Returns `true` if `path_z` is a regular file with execute permission (`X_OK`).
pub fn isExecutableFileOnDisk(path_z: [*:0]const u8) bool {
    if (comptime (is_ios or is_android or is_wasm)) return false;
    if (comptime is_windows) {
        var attr: win32_c.WIN32_FILE_ATTRIBUTE_DATA = .{};
        return win32_c.GetFileAttributesExA(path_z, 0, &attr) != 0 and
            (attr.dwFileAttributes & win32_c.FILE_ATTRIBUTE_DIRECTORY) == 0;
    } else if (comptime is_linux) {
        var stx: std.os.linux.Statx = undefined;
        if (std.os.linux.statx(std.os.linux.AT.FDCWD, path_z, 0, @bitCast(@as(u32, 0x07ff)), &stx) != 0) return false;
        return (stx.mode & std.os.linux.S.IFMT) == std.os.linux.S.IFREG and (stx.mode & 0o111) != 0;
    } else {
        var st: std.c.Stat = undefined;
        if (std.c.stat(path_z, &st) != 0) return false;
        return (st.mode & std.c.S.IFMT) == std.c.S.IFREG and (st.mode & 0o111) != 0 and posix_c.access(path_z, 1) == 0;
    }
}

fn checkWinCandidateWithExts(dir_prefix: []const u8, name: []const u8) bool {
    const win_exts = [_][]const u8{ ".exe", ".cmd", ".bat" };
    const has_ext = std.fs.path.extension(name).len > 0;
    var cand_z: [512:0]u8 = @splat(0);
    if (has_ext or dir_prefix.len == 0) {
        const direct = if (dir_prefix.len == 0)
            std.fmt.bufPrint(cand_z[0..510], "{s}", .{name}) catch return false
        else
            std.fmt.bufPrint(cand_z[0..510], "{s}/{s}", .{ dir_prefix, name }) catch return false;
        cand_z[direct.len] = 0;
        if (isExecutableFileOnDisk(&cand_z)) return true;
        if (has_ext) return false;
    }
    for (win_exts) |ext| {
        const s = if (dir_prefix.len == 0)
            std.fmt.bufPrint(cand_z[0..510], "{s}{s}", .{ name, ext }) catch continue
        else
            std.fmt.bufPrint(cand_z[0..510], "{s}/{s}{s}", .{ dir_prefix, name, ext }) catch continue;
        cand_z[s.len] = 0;
        if (isExecutableFileOnDisk(&cand_z)) return true;
    }
    return false;
}

/// Resolves binary `name` against `$PATH` using direct `stat`/`access` checks (zero subprocess spawn).
pub fn hasExecutableInPath(name: []const u8) bool {
    if (comptime (is_ios or is_android or is_wasm)) return false;
    if (name.len == 0 or name.len >= 240) return false;

    if (std.mem.indexOfAny(u8, name, "/\\") != null) {
        if (comptime is_windows) {
            return checkWinCandidateWithExts("", name);
        } else {
            var direct_z: [512:0]u8 = @splat(0);
            @memcpy(direct_z[0..name.len], name);
            direct_z[name.len] = 0;
            return isExecutableFileOnDisk(&direct_z);
        }
    }

    const path_env_z = getenv("PATH") orelse return false;
    const path_env = std.mem.sliceTo(path_env_z, 0);
    if (path_env.len == 0) return false;

    const sep: u8 = if (comptime is_windows) ';' else ':';
    var it = std.mem.splitScalar(u8, path_env, sep);
    while (it.next()) |raw_dir| {
        const clean_dir = std.mem.trimEnd(u8, raw_dir, "/\\");
        const eff_dir = if (clean_dir.len == 0) "." else clean_dir;
        if (eff_dir.len + 1 + name.len >= 500) continue;

        if (comptime is_windows) {
            if (checkWinCandidateWithExts(eff_dir, name)) return true;
        } else {
            var cand_z: [512:0]u8 = @splat(0);
            const joined = std.fmt.bufPrint(cand_z[0..510], "{s}/{s}", .{ eff_dir, name }) catch continue;
            cand_z[joined.len] = 0;
            if (isExecutableFileOnDisk(&cand_z)) return true;
        }
    }
    return false;
}

/// Computes a fast 64-bit metadata hash combining mtime, ctime, byte size, inode, and macOS flags.
pub fn statMtimeHash(path_z: [*:0]const u8) u64 {
    if (comptime is_windows) {
        var attr: win32_c.WIN32_FILE_ATTRIBUTE_DATA = .{};
        if (win32_c.GetFileAttributesExA(path_z, 0, &attr) != 0) {
            const m_ns: u64 = @intCast(@max(@as(i128, 0), win32_c.filetimeToUnixNs(attr.ftLastWriteTime)));
            const c_ns: u64 = @intCast(@max(@as(i128, 0), win32_c.filetimeToUnixNs(attr.ftCreationTime)));
            const sz: u64 = (@as(u64, attr.nFileSizeHigh) << 32) | @as(u64, attr.nFileSizeLow);
            const flags: u64 = attr.dwFileAttributes;
            return (m_ns ^ (c_ns << 13) ^ (sz *% 0x9E37_79B9) ^ (flags *% 0xC2B2_AE3D_27D4_EB4F)) | 1;
        }
        return 0;
    } else if (comptime is_linux) {
        var stx: std.os.linux.Statx = undefined;
        if (std.os.linux.statx(std.os.linux.AT.FDCWD, path_z, 0, @bitCast(@as(u32, 0x07ff)), &stx) == 0) {
            const sec: u64 = @bitCast(stx.mtime.sec);
            const nsec: u64 = stx.mtime.nsec;
            const csec: u64 = @bitCast(stx.ctime.sec);
            const cnsec: u64 = stx.ctime.nsec;
            const sz: u64 = stx.size;
            const nlink: u64 = stx.nlink;
            const ino: u64 = stx.ino;
            return (sec ^ (nsec << 16) ^ (csec << 8) ^ (cnsec << 24) ^ (sz *% 0x9E37_79B9) ^ (nlink *% 0x517C_C1B7) ^ (ino *% 0x94D0_49BB_1331_11EB)) | 1;
        }
        return 0;
    } else {
        var st: std.c.Stat = undefined;
        if (std.c.stat(path_z, &st) == 0) {
            const mt = st.mtime();
            const ct = st.ctime();
            const sec: u64 = @bitCast(@as(i64, @intCast(mt.sec)));
            const nsec: u64 = @bitCast(@as(i64, @intCast(mt.nsec)));
            const csec: u64 = @bitCast(@as(i64, @intCast(ct.sec)));
            const cnsec: u64 = @bitCast(@as(i64, @intCast(ct.nsec)));
            const sz: u64 = @bitCast(@as(i64, @intCast(st.size)));
            const nlink: u64 = @intCast(st.nlink);
            const ino: u64 = @intCast(st.ino);
            const flags: u64 = if (is_macos) @intCast(st.flags) else 0;
            return (sec ^ (nsec << 16) ^ (csec << 8) ^ (cnsec << 24) ^ (sz *% 0x9E37_79B9) ^ (nlink *% 0x517C_C1B7) ^ (ino *% 0x94D0_49BB_1331_11EB) ^ (flags *% 0xC2B2_AE3D_27D4_EB4F)) | 1;
        }
        return 0;
    }
}

/// Returns the modification timestamp of `path_z` in nanoseconds since the Unix epoch,
/// or `null` if `stat` fails.
pub fn fileMtimeNs(path_z: [*:0]const u8) ?i128 {
    if (comptime is_windows) {
        var attr: win32_c.WIN32_FILE_ATTRIBUTE_DATA = .{};
        if (win32_c.GetFileAttributesExA(path_z, 0, &attr) == 0) return null;
        return win32_c.filetimeToUnixNs(attr.ftLastWriteTime);
    } else if (comptime is_linux) {
        var stx: std.os.linux.Statx = undefined;
        if (std.os.linux.statx(std.os.linux.AT.FDCWD, path_z, 0, @bitCast(@as(u32, 0x07ff)), &stx) != 0) return null;
        return @as(i128, stx.mtime.sec) * 1_000_000_000 + @as(i128, stx.mtime.nsec);
    } else {
        var st: std.c.Stat = undefined;
        if (std.c.stat(path_z, &st) != 0) return null;
        const mt = st.mtime();
        const sec: i128 = @intCast(mt.sec);
        const nsec: i128 = @intCast(mt.nsec);
        return sec * 1_000_000_000 + nsec;
    }
}

/// Returns the modification timestamp of `path_z` in seconds as a `f64`,
/// or `null` if `stat` fails.
pub fn fileMtimeSec(path_z: [*:0]const u8) ?f64 {
    if (comptime is_windows or is_linux) {
        const ns = fileMtimeNs(path_z) orelse return null;
        return @as(f64, @floatFromInt(ns)) * 1e-9;
    } else {
        var st: std.c.Stat = undefined;
        if (std.c.stat(path_z, &st) != 0) return null;
        const mt = st.mtime();
        const sec: f64 = @floatFromInt(mt.sec);
        const nsec: f64 = @floatFromInt(mt.nsec);
        return sec + nsec * 1e-9;
    }
}

/// Returns `true` if `path_z` exists on disk and is a directory (`S_IFDIR`).
pub fn isDirectoryOnDisk(path_z: [*:0]const u8) bool {
    if (comptime is_windows) {
        var attr: win32_c.WIN32_FILE_ATTRIBUTE_DATA = .{};
        if (win32_c.GetFileAttributesExA(path_z, 0, &attr) != 0) {
            return (attr.dwFileAttributes & win32_c.FILE_ATTRIBUTE_DIRECTORY) != 0;
        }
        return false;
    } else if (comptime is_linux) {
        var stx: std.os.linux.Statx = undefined;
        if (std.os.linux.statx(std.os.linux.AT.FDCWD, path_z, 0, @bitCast(@as(u32, 0x07ff)), &stx) == 0) {
            return (stx.mode & 0o170000) == 0o040000;
        }
        return false;
    } else {
        var st: std.c.Stat = undefined;
        if (std.c.stat(path_z, &st) == 0) {
            return (st.mode & 0o170000) == 0o040000;
        }
        return false;
    }
}

/// Returns the byte size of `path_z` if it exists on disk and is a regular file (`S_IFREG`),
/// or `null` otherwise.
pub fn regularFileSizeOnDisk(path_z: [*:0]const u8) ?usize {
    if (comptime is_windows) {
        var attr: win32_c.WIN32_FILE_ATTRIBUTE_DATA = .{};
        if (win32_c.GetFileAttributesExA(path_z, 0, &attr) != 0) {
            if ((attr.dwFileAttributes & win32_c.FILE_ATTRIBUTE_DIRECTORY) != 0) return null;
            const sz: u64 = (@as(u64, attr.nFileSizeHigh) << 32) | @as(u64, attr.nFileSizeLow);
            return @intCast(sz);
        }
        return null;
    } else if (comptime is_linux) {
        var stx: std.os.linux.Statx = undefined;
        if (std.os.linux.statx(std.os.linux.AT.FDCWD, path_z, 0, @bitCast(@as(u32, 0x07ff)), &stx) == 0) {
            if ((stx.mode & 0o170000) != 0o100000) return null;
            return @intCast(stx.size);
        }
        return null;
    } else {
        var st: std.c.Stat = undefined;
        if (std.c.stat(path_z, &st) == 0) {
            if ((st.mode & 0o170000) != 0o100000) return null;
            if (st.size < 0) return 0;
            return @intCast(st.size);
        }
        return null;
    }
}

/// Copies the contents of `src_z` to `dst_z` (unlinking any existing file at `dst_z` first
/// so mapped dynamic libraries are not mutated in place).
pub fn copyFileAtomic(src_z: [*:0]const u8, dst_z: [*:0]const u8) bool {
    const src_f = std.c.fopen(src_z, "rb") orelse return false;
    defer _ = std.c.fclose(src_f);

    _ = unlink(dst_z);
    const dst_f = std.c.fopen(dst_z, "wb") orelse return false;
    defer _ = std.c.fclose(dst_f);

    var buf: [16384]u8 = undefined;
    while (true) {
        const n = std.c.fread(&buf, 1, buf.len, src_f);
        if (n == 0) break;
        if (std.c.fwrite(&buf, 1, n, dst_f) != n) return false;
    }
    return true;
}

var g_dylib_stage_seq: std.atomic.Value(u32) = std.atomic.Value(u32).init(1);

/// Stages `src_path_z` into an immutable, metadata-keyed cache directory
/// (`<tempDirPath()>/lightning_dylib_cache/<stem>_<hash16><ext>`) so unchanged `.dylib`
/// binaries reuse the exact same inode across launches and hot-reloads (preserving XNU's
/// `cs_blobs` code-signature validation cache and eliminating cold-inode `dlopen` stalls).
pub fn stageCachedDylib(src_path_z: [*:0]const u8, out_buf: *[256:0]u8) ?[:0]const u8 {
    const src_slice = std.mem.sliceTo(src_path_z, 0);
    if (src_slice.len == 0) return null;

    const mtime_ns = fileMtimeNs(src_path_z) orelse return null;
    const src_size = regularFileSizeOnDisk(src_path_z) orelse return null;
    if (src_size == 0) return null;

    const tmp_root = tempDirPath();
    var cache_dir_z: [256:0]u8 = @splat(0);
    const cache_dir = std.fmt.bufPrint(cache_dir_z[0..255], "{s}/lightning_dylib_cache", .{tmp_root}) catch return null;
    cache_dir_z[cache_dir.len] = 0;
    _ = mkdir(&cache_dir_z, 0o755);

    var h = std.hash.Wyhash.init(0x4C44_594C_4341_4348);
    h.update(src_slice);
    h.update(std.mem.asBytes(&mtime_ns));
    h.update(std.mem.asBytes(&src_size));
    const key_hash = h.final();

    const raw_stem = std.fs.path.stem(src_slice);
    const stem = if (raw_stem.len > 0) raw_stem[0..@min(raw_stem.len, 64)] else "dylib";
    const raw_ext = std.fs.path.extension(src_slice);
    const eff_ext = if (raw_ext.len > 0 and raw_ext.len <= 16) raw_ext else SharedLibExt;

    out_buf.* = @splat(0);
    const target = std.fmt.bufPrint(
        out_buf[0..255],
        "{s}/{s}_{x:0>16}{s}",
        .{ cache_dir, stem, key_hash, eff_ext },
    ) catch return null;
    out_buf[target.len] = 0;

    if (regularFileSizeOnDisk(out_buf) == src_size) {
        return out_buf[0..target.len :0];
    }

    const pid: i64 = if (comptime is_windows) 0 else @intCast(std.c.getpid());
    const seq = g_dylib_stage_seq.fetchAdd(1, .monotonic);
    var stage_buf: [256:0]u8 = @splat(0);
    const stage_slice = std.fmt.bufPrint(
        stage_buf[0..255],
        "{s}/.stage_{s}_{d}_{d}{s}",
        .{ cache_dir, stem[0..@min(stem.len, 32)], pid, seq, eff_ext },
    ) catch return null;
    stage_buf[stage_slice.len] = 0;

    if (!copyFileAtomic(src_path_z, &stage_buf)) {
        _ = unlink(&stage_buf);
        return null;
    }

    if (rename(&stage_buf, out_buf) != 0) {
        _ = unlink(&stage_buf);
        if (regularFileSizeOnDisk(out_buf) == src_size) {
            return out_buf[0..target.len :0];
        }
        return null;
    }

    return out_buf[0..target.len :0];
}

/// Strips line comments (`// ...`), block comments (`/* ... */`), and trailing commas from JSONC text,
/// returning standard RFC 8259 JSON accepted by `std.json.parseFromSlice`.
pub fn cleanJsonc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out = try allocator.alloc(u8, input.len);
    errdefer allocator.free(out);

    var i: usize = 0;
    var out_len: usize = 0;
    var in_string = false;
    var escaped = false;

    while (i < input.len) {
        const c = input[i];

        if (in_string) {
            out[out_len] = c;
            out_len += 1;
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_string = false;
            }
            i += 1;
            continue;
        }

        if (c == '"') {
            in_string = true;
            escaped = false;
            out[out_len] = c;
            out_len += 1;
            i += 1;
            continue;
        }

        // Line comment: // ...
        if (c == '/' and i + 1 < input.len and input[i + 1] == '/') {
            i += 2;
            while (i < input.len and input[i] != '\n') : (i += 1) {}
            if (i < input.len and input[i] == '\n') {
                out[out_len] = '\n';
                out_len += 1;
                i += 1;
            }
            continue;
        }

        // Block comment: /* ... */
        if (c == '/' and i + 1 < input.len and input[i + 1] == '*') {
            i += 2;
            while (i + 1 < input.len and !(input[i] == '*' and input[i + 1] == '/')) {
                if (input[i] == '\n') {
                    out[out_len] = '\n';
                    out_len += 1;
                }
                i += 1;
            }
            if (i + 1 < input.len) i += 2;
            continue;
        }

        // Trailing comma before '}' or ']'
        if (c == ',') {
            var j = i + 1;
            while (j < input.len) : (j += 1) {
                const jc = input[j];
                if (jc == ' ' or jc == '\t' or jc == '\r' or jc == '\n') continue;
                if (jc == '/' and j + 1 < input.len and input[j + 1] == '/') {
                    j += 2;
                    while (j < input.len and input[j] != '\n') : (j += 1) {}
                    continue;
                }
                if (jc == '/' and j + 1 < input.len and input[j + 1] == '*') {
                    j += 2;
                    while (j + 1 < input.len and !(input[j] == '*' and input[j + 1] == '/')) : (j += 1) {}
                    if (j + 1 < input.len) j += 1;
                    continue;
                }
                break;
            }
            if (j < input.len and (input[j] == '}' or input[j] == ']')) {
                out[out_len] = ' ';
                out_len += 1;
                i += 1;
                continue;
            }
        }

        out[out_len] = c;
        out_len += 1;
        i += 1;
    }

    if (allocator.resize(out, out_len)) {
        return out[0..out_len];
    }
    const shrunk = try allocator.alloc(u8, out_len);
    @memcpy(shrunk, out[0..out_len]);
    allocator.free(out);
    return shrunk;
}

/// Returns `true` if `probe` appears to be binary data (known executable magics or NUL bytes).
pub fn isBinaryContent(probe: []const u8) bool {
    if (probe.len >= 4) {
        const magic = std.mem.readInt(u32, probe[0..4], .little);
        if (magic == 0xFEEDFACF or magic == 0xFEEDFACE or magic == 0xCAFEBABE or magic == 0x464C457F) {
            return true;
        }
    }
    for (probe) |b| {
        if (b == 0) return true;
    }
    return false;
}

/// Returns `true` when `path` is an absolute POSIX or Windows drive path.
pub fn isAbsolutePath(path: []const u8) bool {
    if (path.len == 0) return false;
    if (path[0] == '/' or path[0] == '\\') return true;
    if (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '/' or path[2] == '\\')) return true;
    return false;
}

/// Resolves `rel_path` relative to `root_dir` into NUL-terminated `out_buf`.
pub fn resolvePathInDirZ(root_dir: []const u8, rel_path: []const u8, out_buf: *[512:0]u8) ?[:0]u8 {
    if (rel_path.len == 0) {
        if (root_dir.len == 0 or std.mem.eql(u8, root_dir, ".")) {
            out_buf[0] = '.';
            out_buf[1] = 0;
            return out_buf[0..1 :0];
        }
        if (root_dir.len >= out_buf.len) return null;
        @memcpy(out_buf[0..root_dir.len], root_dir);
        out_buf[root_dir.len] = 0;
        return out_buf[0..root_dir.len :0];
    }
    if (isAbsolutePath(rel_path) or root_dir.len == 0 or std.mem.eql(u8, root_dir, ".")) {
        if (rel_path.len >= out_buf.len) return null;
        @memcpy(out_buf[0..rel_path.len], rel_path);
        out_buf[rel_path.len] = 0;
        return out_buf[0..rel_path.len :0];
    }
    const clean_rel = if (std.mem.startsWith(u8, rel_path, "./")) rel_path[2..] else rel_path;
    const clean_root = std.mem.trimEnd(u8, root_dir, "/");
    if (clean_rel.len == 0 or std.mem.eql(u8, clean_rel, ".")) {
        if (clean_root.len == 0 or clean_root.len >= out_buf.len) return null;
        @memcpy(out_buf[0..clean_root.len], clean_root);
        out_buf[clean_root.len] = 0;
        return out_buf[0..clean_root.len :0];
    }
    const formatted = std.fmt.bufPrint(out_buf[0 .. out_buf.len - 1], "{s}/{s}", .{ clean_root, clean_rel }) catch return null;
    out_buf[formatted.len] = 0;
    return out_buf[0..formatted.len :0];
}

/// Unwraps macOS `.name.icloud` placeholder filenames into `name`, or returns `null`.
pub fn unwrapICloudPlaceholder(name: []const u8) ?[]const u8 {
    if (name.len > 8 and name[0] == '.' and std.mem.endsWith(u8, name, ".icloud")) {
        const unwrapped = name[1 .. name.len - 7];
        if (unwrapped.len > 0 and unwrapped[0] != '.') {
            return unwrapped;
        }
    }
    return null;
}

/// Formats the corresponding `.name.icloud` placeholder path for `path` into `buf`.
pub fn getICloudPlaceholderPath(path: []const u8, buf: *[512:0]u8) ?[*:0]const u8 {
    if (path.len == 0 or path.len >= 490) return null;
    const dir = std.fs.path.dirname(path);
    const base = std.fs.path.basename(path);
    if (base.len == 0) return null;
    if (base.len > 8 and base[0] == '.' and std.mem.endsWith(u8, base, ".icloud")) return null;

    const formatted = if (dir) |d|
        std.fmt.bufPrint(buf[0..510], "{s}/.{s}.icloud", .{ d, base }) catch return null
    else
        std.fmt.bufPrint(buf[0..510], ".{s}.icloud", .{base}) catch return null;

    buf[formatted.len] = 0;
    return @ptrCast(buf[0..formatted.len :0]);
}

var g_atomic_write_seq: std.atomic.Value(u32) = std.atomic.Value(u32).init(1);

/// Writes `slice` atomically to `dest_path_z` using a unique sibling temp file, `fsync`, and `rename`.
pub fn writeSliceToDiskAtomic(dest_path_z: [*:0]const u8, slice: []const u8) bool {
    const dest_slice = std.mem.sliceTo(dest_path_z, 0);
    if (dest_slice.len == 0) return false;

    const pid: i64 = if (comptime is_windows or is_wasm) 0 else @intCast(std.c.getpid());
    const seq = g_atomic_write_seq.fetchAdd(1, .monotonic);

    var tmp_buf: [512:0]u8 = @splat(0);
    const dir = std.fs.path.dirname(dest_slice);
    const base = std.fs.path.basename(dest_slice);

    const tmp_slice = if (dir) |d|
        std.fmt.bufPrint(tmp_buf[0..510], "{s}/.{s}.{d}.{x}.editor_tmp", .{ d, base, pid, seq }) catch null
    else
        std.fmt.bufPrint(tmp_buf[0..510], ".{s}.{d}.{x}.editor_tmp", .{ base, pid, seq }) catch null;

    if (tmp_slice) |tmp_str| {
        tmp_buf[tmp_str.len] = 0;
        const tmp_z: [*:0]const u8 = @ptrCast(tmp_buf[0..tmp_str.len :0]);
        if (std.c.fopen(tmp_z, "wb")) |fp| {
            var write_ok = true;
            if (slice.len > 0) {
                const written = std.c.fwrite(slice.ptr, 1, slice.len, fp);
                if (written != slice.len) write_ok = false;
            }
            if (write_ok) {
                const fd = fileno(fp);
                if (fd >= 0) {
                    _ = fsync(fd);
                }
            }
            _ = std.c.fclose(fp);

            if (write_ok) {
                if (rename(tmp_z, dest_path_z) == 0) {
                    return true;
                }
            }
            _ = unlink(tmp_z);
        }
    }

    // Direct write fallback
    const fp = std.c.fopen(dest_path_z, "wb") orelse return false;
    defer _ = std.c.fclose(fp);
    if (slice.len > 0) {
        const written = std.c.fwrite(slice.ptr, 1, slice.len, fp);
        if (written != slice.len) return false;
    }
    const fd = fileno(fp);
    if (fd >= 0) {
        _ = fsync(fd);
    }
    return true;
}

/// Recursively creates `rel_path` inside `root_dir` (`mkdir -p` semantics, rejecting `..` or leading `/`).
pub fn mkdirRecursiveInDir(root_dir: []const u8, rel_path: []const u8) bool {
    if (rel_path.len == 0 or rel_path.len >= 254 or rel_path[0] == '/' or std.mem.indexOfPos(u8, rel_path, 0, "..") != null) {
        return false;
    }
    var buf: [256]u8 = undefined;
    var i: usize = 0;
    while (i <= rel_path.len) : (i += 1) {
        if (i == rel_path.len or rel_path[i] == '/') {
            if (i > 0) {
                @memcpy(buf[0..i], rel_path[0..i]);
                var full_z: [512:0]u8 = @splat(0);
                if (resolvePathInDirZ(root_dir, buf[0..i], &full_z)) |fz| {
                    _ = mkdir(fz.ptr, 0o755);
                }
            }
        }
    }
    var final_z: [512:0]u8 = @splat(0);
    const final_slice = resolvePathInDirZ(root_dir, rel_path, &final_z) orelse return false;
    return isDirectoryOnDisk(final_slice.ptr);
}

/// Recursively deletes `rel_dir` inside `root_dir` up to `depth <= 12`.
pub fn removeDirectoryRecursiveInDir(root_dir: []const u8, rel_dir: []const u8, depth: usize) bool {
    if (depth > 12 or rel_dir.len == 0 or rel_dir.len >= 254) return false;
    if (std.mem.eql(u8, rel_dir, ".") or std.mem.eql(u8, rel_dir, "..") or rel_dir[0] == '/' or std.mem.indexOfPos(u8, rel_dir, 0, "..") != null) {
        return false;
    }

    var dir_z: [512:0]u8 = @splat(0);
    const dir_slice = resolvePathInDirZ(root_dir, rel_dir, &dir_z) orelse return false;

    {
        const dirp = opendir(dir_slice.ptr) orelse return false;
        defer _ = closedir(dirp);

        while (readdir(dirp)) |ent| {
            const name = direntName(ent);
            if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;

            var child_rel_buf: [256]u8 = undefined;
            const child_rel = std.fmt.bufPrint(&child_rel_buf, "{s}/{s}", .{ rel_dir, name }) catch continue;
            var child_z: [512:0]u8 = @splat(0);
            const child_full = resolvePathInDirZ(root_dir, child_rel, &child_z) orelse continue;

            const is_dir = if (ent.d_type == DT_DIR)
                true
            else if (ent.d_type == 0)
                isDirectoryOnDisk(child_full.ptr)
            else
                false;

            if (is_dir) {
                _ = removeDirectoryRecursiveInDir(root_dir, child_rel, depth + 1);
            } else {
                _ = unlink(child_full.ptr);
            }
        }
    }

    return rmdir(dir_slice.ptr) == 0;
}

test "fs_util: isDirectoryOnDisk, regularFileSizeOnDisk, fileMtimeNs, and copyFileAtomic" {
    try std.testing.expect(isDirectoryOnDisk("/tmp"));
    try std.testing.expect(!isDirectoryOnDisk("/tmp/__nonexistent_dir_fs_util_test__"));

    const src_path: [*:0]const u8 = "/tmp/skia_fs_util_test_src.tmp";
    const dst_path: [*:0]const u8 = "/tmp/skia_fs_util_test_dst.tmp";
    _ = unlink(src_path);
    _ = unlink(dst_path);
    defer {
        _ = unlink(src_path);
        _ = unlink(dst_path);
    }

    const payload = "platform fs_util atomic copy verification payload\n";
    {
        const fp = std.c.fopen(src_path, "wb") orelse return error.OpenFailed;
        defer _ = std.c.fclose(fp);
        try std.testing.expectEqual(payload.len, std.c.fwrite(payload.ptr, 1, payload.len, fp));
    }

    try std.testing.expect(!isDirectoryOnDisk(src_path));
    try std.testing.expect(!isDatalessFileOnDisk(src_path));
    try std.testing.expect(!isDatalessSliceOnDisk("/tmp/skia_fs_util_test_src.tmp"));
    try std.testing.expectEqual(@as(?usize, payload.len), regularFileSizeOnDisk(src_path));
    try std.testing.expect(fileMtimeNs(src_path) != null);
    try std.testing.expect(fileMtimeNs(src_path).? > 0);
    try std.testing.expect(fileMtimeSec(src_path) != null);
    try std.testing.expect(fileMtimeSec(src_path).? > 0);

    try std.testing.expect(copyFileAtomic(src_path, dst_path));
    try std.testing.expectEqual(@as(?usize, payload.len), regularFileSizeOnDisk(dst_path));

    const dst_fp = std.c.fopen(dst_path, "rb") orelse return error.OpenFailed;
    defer _ = std.c.fclose(dst_fp);
    var read_buf: [128]u8 = undefined;
    const n = std.c.fread(&read_buf, 1, read_buf.len, dst_fp);
    try std.testing.expectEqualStrings(payload, read_buf[0..n]);
}

test "fs_util: cleanJsonc, writeSliceToDiskAtomic, mkdirRecursiveInDir, removeDirectoryRecursiveInDir, and isBinaryContent" {
    const raw_jsonc =
        \\{
        \\  // comment with "quoted" text
        \\  "url": "https://example.com//keep", /* block
        \\     comment */
        \\  "items": [1, 2, ],
        \\}
    ;
    const cleaned = try cleanJsonc(std.testing.allocator, raw_jsonc);
    defer std.testing.allocator.free(cleaned);

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, cleaned, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("https://example.com//keep", parsed.value.object.get("url").?.string);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.object.get("items").?.array.items.len);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [512]u8 = undefined;
    const root_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &root_buf);
    const root_abs = root_buf[0..root_len];

    try std.testing.expect(mkdirRecursiveInDir(root_abs, "nested/sub"));
    var file_z: [512:0]u8 = @splat(0);
    const target_z = resolvePathInDirZ(root_abs, "nested/sub/data.txt", &file_z).?;
    const body = "atomic disk payload\n";
    try std.testing.expect(writeSliceToDiskAtomic(target_z.ptr, body));
    try std.testing.expectEqual(@as(?usize, body.len), regularFileSizeOnDisk(target_z.ptr));

    try std.testing.expect(removeDirectoryRecursiveInDir(root_abs, "nested", 0));
    try std.testing.expect(!pathExistsOnDisk(target_z.ptr));

    try std.testing.expect(isBinaryContent(&.{ 0xCF, 0xFA, 0xED, 0xFE }));
    try std.testing.expect(isBinaryContent("abc\x00def"));
    try std.testing.expect(!isBinaryContent("plain utf8 text\n"));

    var raw_file_z: [512:0]u8 = @splat(0);
    const raw_target = resolvePathInDirZ(root_abs, "raw_io_test.txt", &raw_file_z).?;
    const raw_body = "zero-alloc raw write payload\n";
    try std.testing.expect(writeRawFileZ(raw_target.ptr, raw_body));
    try std.testing.expectEqual(@as(?usize, raw_body.len), regularFileSizeOnDisk(raw_target.ptr));
    _ = unlink(raw_target.ptr);
}

test "fs_util: stageCachedDylib reuses unchanged cached binary and invalidates on update" {
    const src_path: [*:0]const u8 = "/tmp/skia_fs_util_stage_test.dylib";
    _ = unlink(src_path);
    defer _ = unlink(src_path);

    const payload1 = "fake-macho-payload-v1\n";
    try std.testing.expect(writeRawFileZ(src_path, payload1));

    var out1: [256:0]u8 = @splat(0);
    const cached1 = stageCachedDylib(src_path, &out1) orelse return error.StageFailed;
    defer _ = unlink(cached1.ptr);
    try std.testing.expectEqual(@as(?usize, payload1.len), regularFileSizeOnDisk(cached1.ptr));

    const sig1 = statMtimeHash(cached1.ptr);
    var out2: [256:0]u8 = @splat(0);
    const cached2 = stageCachedDylib(src_path, &out2) orelse return error.StageFailed;
    try std.testing.expectEqualStrings(cached1, cached2);
    try std.testing.expectEqual(sig1, statMtimeHash(cached2.ptr));

    // Rewrite with a different size to guarantee key invalidation even within sub-tick fs clocks
    const payload2 = "fake-macho-payload-v2-longer-content\n";
    try std.testing.expect(writeRawFileZ(src_path, payload2));

    var out3: [256:0]u8 = @splat(0);
    const cached3 = stageCachedDylib(src_path, &out3) orelse return error.StageFailed;
    defer _ = unlink(cached3.ptr);
    try std.testing.expect(!std.mem.eql(u8, cached1, cached3));
    try std.testing.expectEqual(@as(?usize, payload2.len), regularFileSizeOnDisk(cached3.ptr));
}

test "fs_util: hasExecutableInPath resolves system binaries without subprocess spawn" {
    const sys_bin = if (comptime is_windows) "cmd" else "sh";
    try std.testing.expect(hasExecutableInPath(sys_bin));
    try std.testing.expect(!hasExecutableInPath("__nonexistent_lightning_bin_xyz__"));
    try std.testing.expect(!hasExecutableInPath(""));
}

test "fs_util: concurrent writeSliceToDiskAtomic succeeds cleanly without temp leaks" {
    if (comptime is_wasm) return;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [512]u8 = undefined;
    const root_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &root_buf);
    const root_abs = root_buf[0..root_len];

    var dest_buf: [600:0]u8 = @splat(0);
    const dest_z = try std.fmt.bufPrintSentinel(&dest_buf, "{s}/concurrent_target.txt", .{root_abs}, 0);
    var dir_z_buf: [600:0]u8 = @splat(0);
    const dir_z = try std.fmt.bufPrintSentinel(&dir_z_buf, "{s}", .{root_abs}, 0);

    const payloads = [4][]const u8{
        "thread-0-atomic-payload-alpha\n",
        "thread-1-atomic-payload-bravo\n",
        "thread-2-atomic-payload-charlie\n",
        "thread-3-atomic-payload-delta\n",
    };

    const Writer = struct {
        fn run(target: [*:0]const u8, body: []const u8, ok: *std.atomic.Value(bool)) void {
            for (0..50) |_| {
                if (!writeSliceToDiskAtomic(target, body)) {
                    ok.store(false, .release);
                    return;
                }
            }
        }
    };

    var all_ok = std.atomic.Value(bool).init(true);
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*t, idx| {
        t.* = try std.Thread.spawn(.{}, Writer.run, .{ dest_z.ptr, payloads[idx], &all_ok });
    }
    for (&threads) |t| t.join();
    try std.testing.expect(all_ok.load(.acquire));

    const fd = std.c.open(dest_z.ptr, .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));
    try std.testing.expect(fd >= 0);
    defer _ = std.c.close(fd);
    var read_buf: [128]u8 = undefined;
    const rn = std.c.read(fd, &read_buf, read_buf.len);
    try std.testing.expect(rn > 0);
    const final_slice = read_buf[0..@intCast(rn)];
    var matched_payload = false;
    for (payloads) |p| {
        if (std.mem.eql(u8, final_slice, p)) matched_payload = true;
    }
    try std.testing.expect(matched_payload);

    const dp = opendir(dir_z.ptr) orelse return error.OpenDirFailed;
    defer _ = closedir(dp);
    while (readdir(dp)) |ent| {
        const nm = direntName(ent);
        try std.testing.expect(!std.mem.endsWith(u8, nm, ".editor_tmp"));
    }
}

test "fs_util: readFdBounded and runArgvCapture execute cleanly" {
    if (comptime (is_windows or is_ios or is_android or is_wasm)) return;

    const out = runArgvCapture(std.testing.allocator, "", &.{ "/bin/echo", "hello world" }, 256) orelse return error.RunFailed;
    defer out.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(i32, 0), out.exit_code);
    try std.testing.expectEqualStrings("hello world\n", out.data);

    var pipe_fds: [2]c_int = .{ -1, -1 };
    try std.testing.expectEqual(@as(c_int, 0), posix_c.pipe(&pipe_fds));
    defer closeRaw(pipe_fds[0]);
    try std.testing.expect(writeAllRaw(pipe_fds[1], "bounded-payload"));
    closeRaw(pipe_fds[1]);

    var buf: [64]u8 = undefined;
    const n = readFdBounded(pipe_fds[0], &buf);
    try std.testing.expectEqualStrings("bounded-payload", buf[0..n]);
}
