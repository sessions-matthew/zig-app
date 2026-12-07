//! Cross-Platform HTTPS Client, Digest Verifier, Pure-Zig `.tar.gz` Extractor,
//! and External Browser / OAuth Launcher (`src/platform/http_fetch.zig`).
//!
//! Uses `NSURLSession` via zero-`@cImport` Objective-C runtime (`objc.zig`) on iOS and macOS,
//! POSIX `file://` direct I/O for local/offline paths, and Zig 0.17 `std.compress.flate` +
//! `std.tar.Iterator` (avoiding `std.Io.Threaded` on `.ios`) for streaming `.tar.gz` extraction.

const std = @import("std");
const builtin = @import("builtin");
const objc = @import("macos/objc.zig");
const fs_util = @import("fs_util.zig");
const bundle = @import("bundle.zig");
const async_stream = @import("async_stream.zig");

const is_macos = (builtin.os.tag == .macos);
const is_ios = (builtin.os.tag == .ios);
const is_apple = (is_macos or is_ios);
const is_windows = (builtin.os.tag == .windows);
const is_wasm = builtin.cpu.arch.isWasm();

const c_ext = if (!is_windows and !is_wasm) struct {
    extern "c" fn chmod(path: [*:0]const u8, mode: c_uint) c_int;
    extern "c" fn symlink(target: [*:0]const u8, linkpath: [*:0]const u8) c_int;
} else struct {};

const apple_dispatch = if (is_apple) struct {
    pub extern "c" var _dispatch_main_q: anyopaque;
    pub extern "c" fn dispatch_semaphore_create(value: isize) ?*anyopaque;
    pub extern "c" fn dispatch_semaphore_signal(dsema: ?*anyopaque) isize;
    pub extern "c" fn dispatch_semaphore_wait(dsema: ?*anyopaque, timeout: u64) isize;
    pub extern "c" fn dispatch_time(when: u64, delta: i64) u64;
    pub extern "c" fn dispatch_release(obj: ?*anyopaque) void;
    pub extern "c" fn dispatch_async_f(
        queue: ?*anyopaque,
        context: ?*anyopaque,
        work: *const fn (?*anyopaque) callconv(.c) void,
    ) void;
} else struct {};

pub const HttpHeader = struct {
    name: []const u8,
    value: []const u8,
};

pub const HttpRequestOptions = struct {
    method: []const u8 = "GET",
    headers: []const HttpHeader = &.{},
    body: ?[]const u8 = null,
    timeout_secs: f64 = 180.0,
    progress_prefix: ?[]const u8 = null,
};

pub const HttpResponse = struct {
    status_code: u16 = 0,
    body: []u8 = &.{},
    allocator: std.mem.Allocator,

    pub fn deinit(self: *HttpResponse) void {
        if (self.body.len > 0) {
            self.allocator.free(self.body);
            self.body = &.{};
        }
    }
};

pub const FetchError = error{
    InvalidUrl,
    RequestFailed,
    HttpError,
    FileOpenFailed,
    WriteFailed,
    Canceled,
    OutOfMemory,
};

// ============================================================================
// Apple NSURLSession Streaming Delegate Transport
// ============================================================================

const MaxActiveTransfers = 16;

const TransferSlot = struct {
    in_use: bool = false,
    delegate: objc.id = null,
    out_fp: ?*std.c.FILE = null,
    mem_buf: ?*std.ArrayListUnmanaged(u8) = null,
    mem_alloc: std.mem.Allocator = std.heap.c_allocator,
    sem: ?*anyopaque = null,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    status_code: u16 = 0,
    expected_bytes: i64 = -1,
    received_bytes: usize = 0,
    next_progress_bytes: usize = 2 * 1024 * 1024,
    write_failed: bool = false,
    net_failed: bool = false,
    log_stream: async_stream.StreamWriter = .{},
    progress_prefix: []const u8 = "",
};

var g_transfer_lock: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
var g_transfer_slots: [MaxActiveTransfers]TransferSlot = @splat(.{});
var g_delegate_reg_state: std.atomic.Value(u8) = std.atomic.Value(u8).init(0); // 0=uninit, 1=initing, 2=ready

fn lockTransfers() void {
    while (g_transfer_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

fn unlockTransfers() void {
    g_transfer_lock.store(0, .release);
}

fn ensureHttpDelegateClass() void {
    if (comptime !is_apple) return;
    const cur = g_delegate_reg_state.load(.acquire);
    if (cur == 2) return;
    if (g_delegate_reg_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
        if (objc.objc_getClass("LightningHttpDelegate") == null) {
            const NSObject = objc.objc_getClass("NSObject");
            const cls = objc.objc_allocateClassPair(NSObject, "LightningHttpDelegate", 0);
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("URLSession:dataTask:didReceiveData:"),
                @ptrCast(&httpDidReceiveData),
                "v@:@@@",
            );
            _ = objc.class_addMethod(
                cls,
                objc.sel_registerName("URLSession:task:didCompleteWithError:"),
                @ptrCast(&httpDidComplete),
                "v@:@@@",
            );
            objc.objc_registerClassPair(cls);
        }
        g_delegate_reg_state.store(2, .release);
    } else {
        while (g_delegate_reg_state.load(.acquire) != 2) {
            std.atomic.spinLoopHint();
        }
    }
}

fn findSlotByDelegateLocked(del: objc.id) ?*TransferSlot {
    if (del == null) return null;
    for (&g_transfer_slots) |*s| {
        if (s.in_use and s.delegate == del) return s;
    }
    return null;
}

fn captureHttpResponseHeadersLocked(slot: *TransferSlot, task: objc.id) void {
    if (task == null) return;
    const resp = objc.msgSend0(task, objc.id, "response") orelse return;
    const status_sel = objc.sel_registerName("statusCode");
    if (objc.msgSend1(resp, bool, "respondsToSelector:", status_sel)) {
        const sc = objc.msgSend0(resp, isize, "statusCode");
        if (sc >= 0 and sc <= 999) {
            slot.status_code = @intCast(sc);
        }
    }
    if (slot.expected_bytes < 0) {
        const exp_sel = objc.sel_registerName("expectedContentLength");
        if (objc.msgSend1(resp, bool, "respondsToSelector:", exp_sel)) {
            slot.expected_bytes = objc.msgSend0(resp, i64, "expectedContentLength");
        }
    }
}

fn httpDidReceiveData(
    self_del: objc.id,
    _: objc.SEL,
    _: objc.id,
    data_task: objc.id,
    ns_data: objc.id,
) callconv(.c) void {
    if (comptime !is_apple) return;
    if (ns_data == null) return;
    const len = objc.msgSend0(ns_data, usize, "length");
    if (len == 0) return;
    const ptr = objc.msgSend0(ns_data, ?[*]const u8, "bytes") orelse return;
    const chunk = ptr[0..len];

    lockTransfers();
    defer unlockTransfers();

    const slot = findSlotByDelegateLocked(self_del) orelse return;
    if (slot.done.load(.acquire) or slot.write_failed) return;
    captureHttpResponseHeadersLocked(slot, data_task);

    // Avoid spilling error page payloads into output files on HTTP 4xx/5xx.
    if (slot.out_fp != null and slot.status_code >= 400) return;

    if (slot.out_fp) |fp| {
        if (std.c.fwrite(chunk.ptr, 1, chunk.len, fp) != chunk.len) {
            slot.write_failed = true;
            return;
        }
    } else if (slot.mem_buf) |mb| {
        mb.appendSlice(slot.mem_alloc, chunk) catch {
            slot.write_failed = true;
            return;
        };
    }

    slot.received_bytes += chunk.len;
    if (slot.progress_prefix.len > 0 and slot.log_stream.write_fn != null) {
        if (slot.received_bytes >= slot.next_progress_bytes) {
            var pbuf: [160]u8 = undefined;
            const line = if (slot.expected_bytes > 0)
                std.fmt.bufPrint(&pbuf, "{s} {d:.1} / {d:.1} MB\n", .{
                    slot.progress_prefix,
                    @as(f64, @floatFromInt(slot.received_bytes)) / (1024.0 * 1024.0),
                    @as(f64, @floatFromInt(slot.expected_bytes)) / (1024.0 * 1024.0),
                }) catch ""
            else
                std.fmt.bufPrint(&pbuf, "{s} {d:.1} MB\n", .{
                    slot.progress_prefix,
                    @as(f64, @floatFromInt(slot.received_bytes)) / (1024.0 * 1024.0),
                }) catch "";
            if (line.len > 0) slot.log_stream.write(line);
            slot.next_progress_bytes = slot.received_bytes + 4 * 1024 * 1024;
        }
    }
}

fn httpDidComplete(
    self_del: objc.id,
    _: objc.SEL,
    _: objc.id,
    task: objc.id,
    ns_err: objc.id,
) callconv(.c) void {
    if (comptime !is_apple) return;

    var sem_to_signal: ?*anyopaque = null;
    {
        lockTransfers();
        defer unlockTransfers();
        if (findSlotByDelegateLocked(self_del)) |slot| {
            captureHttpResponseHeadersLocked(slot, task);
            if (ns_err != null) {
                slot.net_failed = true;
            }
            slot.done.store(true, .release);
            sem_to_signal = slot.sem;
        }
    }
    if (sem_to_signal) |sem| {
        _ = apple_dispatch.dispatch_semaphore_signal(sem);
    }
}

fn allocDupeZ(alloc: std.mem.Allocator, s: []const u8) ![:0]u8 {
    const buf = try alloc.allocSentinel(u8, s.len, 0);
    @memcpy(buf[0..s.len], s);
    return buf;
}

fn runAppleUrlSessionTransfer(
    url: []const u8,
    opts: HttpRequestOptions,
    out_fp: ?*std.c.FILE,
    mem_buf: ?*std.ArrayListUnmanaged(u8),
    mem_alloc: std.mem.Allocator,
    log_stream: async_stream.StreamWriter,
) FetchError!u16 {
    if (comptime !is_apple) return error.RequestFailed;
    ensureHttpDelegateClass();

    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);

    const url_z = allocDupeZ(std.heap.c_allocator, url) catch return error.OutOfMemory;
    defer std.heap.c_allocator.free(url_z);

    const NSURL = objc.objc_getClass("NSURL") orelse return error.RequestFailed;
    const ns_url_str = objc.nsString(url_z.ptr) orelse return error.InvalidUrl;
    const ns_url = objc.msgSend1(NSURL, objc.id, "URLWithString:", ns_url_str) orelse return error.InvalidUrl;

    const NSMutableURLRequest = objc.objc_getClass("NSMutableURLRequest") orelse return error.RequestFailed;
    const req = objc.msgSend3(
        NSMutableURLRequest,
        objc.id,
        "requestWithURL:cachePolicy:timeoutInterval:",
        ns_url,
        @as(usize, 1), // NSURLRequestReloadIgnoringLocalCacheData
        opts.timeout_secs,
    ) orelse return error.RequestFailed;

    const method_z = allocDupeZ(std.heap.c_allocator, opts.method) catch return error.OutOfMemory;
    defer std.heap.c_allocator.free(method_z);
    _ = objc.msgSend1(req, void, "setHTTPMethod:", objc.nsString(method_z.ptr));

    var saw_ua = false;
    for (opts.headers) |hdr| {
        if (std.ascii.eqlIgnoreCase(hdr.name, "User-Agent")) saw_ua = true;
        const name_z = allocDupeZ(std.heap.c_allocator, hdr.name) catch return error.OutOfMemory;
        defer std.heap.c_allocator.free(name_z);
        const val_z = allocDupeZ(std.heap.c_allocator, hdr.value) catch return error.OutOfMemory;
        defer std.heap.c_allocator.free(val_z);
        _ = objc.msgSend2(req, void, "setValue:forHTTPHeaderField:", objc.nsString(val_z.ptr), objc.nsString(name_z.ptr));
    }
    if (!saw_ua) {
        _ = objc.msgSend2(
            req,
            void,
            "setValue:forHTTPHeaderField:",
            objc.nsString("Lightning-Editor/0.1"),
            objc.nsString("User-Agent"),
        );
    }

    if (opts.body) |body_bytes| {
        const NSData = objc.objc_getClass("NSData") orelse return error.RequestFailed;
        const ns_body = objc.msgSend2(
            NSData,
            objc.id,
            "dataWithBytes:length:",
            body_bytes.ptr,
            body_bytes.len,
        ) orelse return error.RequestFailed;
        _ = objc.msgSend1(req, void, "setHTTPBody:", ns_body);
    }

    const DelCls = objc.objc_getClass("LightningHttpDelegate") orelse return error.RequestFailed;
    const del_alloc = objc.msgSend0(DelCls, objc.id, "alloc");
    const del = objc.msgSend0(del_alloc, objc.id, "init") orelse return error.RequestFailed;
    defer _ = objc.msgSend0(del, void, "release");

    const sem = apple_dispatch.dispatch_semaphore_create(0) orelse return error.RequestFailed;
    defer apple_dispatch.dispatch_release(sem);

    var slot_ptr: ?*TransferSlot = null;
    {
        lockTransfers();
        defer unlockTransfers();
        for (&g_transfer_slots) |*s| {
            if (!s.in_use) {
                s.* = .{
                    .in_use = true,
                    .delegate = del,
                    .out_fp = out_fp,
                    .mem_buf = mem_buf,
                    .mem_alloc = mem_alloc,
                    .sem = sem,
                    .log_stream = log_stream,
                    .progress_prefix = opts.progress_prefix orelse "",
                };
                slot_ptr = s;
                break;
            }
        }
    }
    const slot = slot_ptr orelse return error.RequestFailed;
    defer {
        lockTransfers();
        slot.* = .{};
        unlockTransfers();
    }

    const NSURLSessionConfiguration = objc.objc_getClass("NSURLSessionConfiguration") orelse return error.RequestFailed;
    const cfg = objc.msgSend0(NSURLSessionConfiguration, objc.id, "ephemeralSessionConfiguration") orelse return error.RequestFailed;
    const NSURLSession = objc.objc_getClass("NSURLSession") orelse return error.RequestFailed;
    const session = objc.msgSend3(
        NSURLSession,
        objc.id,
        "sessionWithConfiguration:delegate:delegateQueue:",
        cfg,
        del,
        @as(objc.id, null),
    ) orelse return error.RequestFailed;
    defer _ = objc.msgSend0(session, void, "finishTasksAndInvalidate");

    const task = objc.msgSend1(session, objc.id, "dataTaskWithRequest:", req) orelse return error.RequestFailed;
    _ = objc.msgSend0(task, void, "resume");

    var canceled = false;
    while (!slot.done.load(.acquire)) {
        if (log_stream.isCanceled()) {
            canceled = true;
            _ = objc.msgSend0(task, void, "cancel");
            break;
        }
        const t = apple_dispatch.dispatch_time(0, 50_000_000);
        _ = apple_dispatch.dispatch_semaphore_wait(sem, t);
    }

    // Drain slightly if canceled so NSURLSession finishes calling delegate callbacks before slot clears
    if (canceled and !slot.done.load(.acquire)) {
        var spins: usize = 0;
        while (!slot.done.load(.acquire) and spins < 40) : (spins += 1) {
            const t = apple_dispatch.dispatch_time(0, 25_000_000);
            _ = apple_dispatch.dispatch_semaphore_wait(sem, t);
        }
        return error.Canceled;
    }

    lockTransfers();
    const final_status = slot.status_code;
    const w_fail = slot.write_failed;
    const n_fail = slot.net_failed;
    unlockTransfers();

    if (w_fail) return error.WriteFailed;
    if (n_fail and final_status == 0) return error.RequestFailed;
    return final_status;
}

// ============================================================================
// File:// and Non-Apple Curl Fallback
// ============================================================================

fn handleFileUrlAlloc(allocator: std.mem.Allocator, url: []const u8) FetchError!HttpResponse {
    const raw_path = url["file://".len..];
    var path_buf: [1024]u8 = undefined;
    const path_z = bundle.bufPrintZ(&path_buf, "{s}", .{raw_path}) catch return error.InvalidUrl;
    const bytes = bundle.readFileAllocZ(allocator, path_z.ptr) catch return error.RequestFailed;
    return .{
        .status_code = 200,
        .body = bytes,
        .allocator = allocator,
    };
}

fn handleFileUrlDownload(url: []const u8, out_fp: *std.c.FILE) FetchError!u16 {
    const raw_path = url["file://".len..];
    var path_buf: [1024]u8 = undefined;
    const path_z = bundle.bufPrintZ(&path_buf, "{s}", .{raw_path}) catch return error.InvalidUrl;
    const src_fp = std.c.fopen(path_z.ptr, "rb") orelse return error.FileOpenFailed;
    defer _ = std.c.fclose(src_fp);

    var buf: [32768]u8 = undefined;
    while (true) {
        const n = std.c.fread(&buf, 1, buf.len, src_fp);
        if (n == 0) break;
        if (std.c.fwrite(&buf, 1, n, out_fp) != n) return error.WriteFailed;
    }
    return 200;
}

fn runCurlFallback(
    allocator: std.mem.Allocator,
    url: []const u8,
    opts: HttpRequestOptions,
    dst_tmp_z: ?[*:0]const u8,
) FetchError!HttpResponse {
    var cmd = std.ArrayListUnmanaged(u8).empty;
    defer cmd.deinit(std.heap.c_allocator);

    const a = std.heap.c_allocator;
    cmd.appendSlice(a, "curl -sS -L") catch return error.OutOfMemory;
    if (!std.mem.eql(u8, opts.method, "GET")) {
        cmd.appendSlice(a, " -X '") catch return error.OutOfMemory;
        cmd.appendSlice(a, opts.method) catch return error.OutOfMemory;
        cmd.append(a, '\'') catch return error.OutOfMemory;
    }
    for (opts.headers) |h| {
        cmd.appendSlice(a, " -H '") catch return error.OutOfMemory;
        cmd.appendSlice(a, h.name) catch return error.OutOfMemory;
        cmd.appendSlice(a, ": ") catch return error.OutOfMemory;
        cmd.appendSlice(a, h.value) catch return error.OutOfMemory;
        cmd.append(a, '\'') catch return error.OutOfMemory;
    }
    if (dst_tmp_z) |dz| {
        cmd.appendSlice(a, " -w '%{http_code}' -o '") catch return error.OutOfMemory;
        cmd.appendSlice(a, std.mem.sliceTo(dz, 0)) catch return error.OutOfMemory;
        cmd.append(a, '\'') catch return error.OutOfMemory;
    }
    cmd.appendSlice(a, " '") catch return error.OutOfMemory;
    cmd.appendSlice(a, url) catch return error.OutOfMemory;
    cmd.append(a, '\'') catch return error.OutOfMemory;
    cmd.append(a, 0) catch return error.OutOfMemory;

    const cmd_z: [*:0]const u8 = @ptrCast(cmd.items.ptr);
    const fp = fs_util.popen(cmd_z, "r") orelse return error.RequestFailed;
    var raw = std.ArrayListUnmanaged(u8).empty;
    defer raw.deinit(a);
    var rbuf: [16384]u8 = undefined;
    while (true) {
        const n = std.c.fread(&rbuf, 1, rbuf.len, fp);
        if (n == 0) break;
        raw.appendSlice(a, rbuf[0..n]) catch {
            _ = fs_util.pclose(fp);
            return error.OutOfMemory;
        };
    }
    const rc = fs_util.pclose(fp);
    if (rc != 0 and dst_tmp_z == null) return error.RequestFailed;

    if (dst_tmp_z != null) {
        const sc = std.fmt.parseInt(u16, std.mem.trim(u8, raw.items, " \t\r\n"), 10) catch 0;
        if (sc == 0) return error.RequestFailed;
        return .{ .status_code = sc, .allocator = allocator };
    }
    const owned = allocator.dupe(u8, raw.items) catch return error.OutOfMemory;
    return .{ .status_code = 200, .body = owned, .allocator = allocator };
}

// ============================================================================
// Public HTTP Client API
// ============================================================================

pub fn fetchBytesAlloc(
    allocator: std.mem.Allocator,
    url: []const u8,
    opts: HttpRequestOptions,
    log_stream: async_stream.StreamWriter,
) FetchError!HttpResponse {
    if (std.mem.startsWith(u8, url, "file://")) {
        return handleFileUrlAlloc(allocator, url);
    }
    if (!std.mem.startsWith(u8, url, "http://") and !std.mem.startsWith(u8, url, "https://")) {
        return error.InvalidUrl;
    }

    if (comptime is_apple) {
        var buf = std.ArrayListUnmanaged(u8).empty;
        errdefer buf.deinit(allocator);
        const status = try runAppleUrlSessionTransfer(url, opts, null, &buf, allocator, log_stream);
        return .{
            .status_code = status,
            .body = buf.toOwnedSlice(allocator) catch return error.OutOfMemory,
            .allocator = allocator,
        };
    } else {
        return runCurlFallback(allocator, url, opts, null);
    }
}

pub fn downloadToFile(
    url: []const u8,
    dst_path_z: [*:0]const u8,
    opts: HttpRequestOptions,
    log_stream: async_stream.StreamWriter,
) FetchError!u16 {
    const dst_slice = std.mem.sliceTo(dst_path_z, 0);
    if (dst_slice.len == 0 or dst_slice.len >= 960) return error.FileOpenFailed;

    var tmp_buf: [1024]u8 = undefined;
    const tmp_z = bundle.bufPrintZ(&tmp_buf, "{s}.part", .{dst_slice}) catch return error.FileOpenFailed;
    _ = fs_util.unlink(tmp_z.ptr);

    var status: u16 = 0;
    {
        const fp = std.c.fopen(tmp_z.ptr, "wb") orelse return error.FileOpenFailed;
        var closed = false;
        errdefer {
            if (!closed) _ = std.c.fclose(fp);
            _ = fs_util.unlink(tmp_z.ptr);
        }

        if (std.mem.startsWith(u8, url, "file://")) {
            status = try handleFileUrlDownload(url, fp);
        } else if (std.mem.startsWith(u8, url, "http://") or std.mem.startsWith(u8, url, "https://")) {
            if (comptime is_apple) {
                status = try runAppleUrlSessionTransfer(url, opts, fp, null, std.heap.c_allocator, log_stream);
            } else {
                _ = std.c.fclose(fp);
                closed = true;
                const resp = try runCurlFallback(std.heap.c_allocator, url, opts, tmp_z.ptr);
                status = resp.status_code;
            }
        } else {
            return error.InvalidUrl;
        }
        if (!closed) {
            _ = std.c.fclose(fp);
            closed = true;
        }
    }

    if (status < 200 or status >= 400) {
        _ = fs_util.unlink(tmp_z.ptr);
        return error.HttpError;
    }

    _ = fs_util.unlink(dst_path_z);
    if (fs_util.rename(tmp_z.ptr, dst_path_z) != 0) {
        _ = fs_util.unlink(tmp_z.ptr);
        return error.WriteFailed;
    }
    return status;
}

// ============================================================================
// Cryptographic Digest Helpers (Streaming 64 KB Chunks)
// ============================================================================

pub fn computeFileSha256Hex(path_z: [*:0]const u8, out_hex: *[64]u8) ![]const u8 {
    const fp = std.c.fopen(path_z, "rb") orelse return error.FileOpenFailed;
    defer _ = std.c.fclose(fp);

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = std.c.fread(&buf, 1, buf.len, fp);
        if (n == 0) break;
        hasher.update(buf[0..n]);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex_chars = "0123456789abcdef";
    for (digest, 0..) |b, i| {
        out_hex[i * 2] = hex_chars[b >> 4];
        out_hex[i * 2 + 1] = hex_chars[b & 0x0F];
    }
    return out_hex[0..64];
}

pub fn computeFileSha512Hex(path_z: [*:0]const u8, out_hex: *[128]u8) ![]const u8 {
    const fp = std.c.fopen(path_z, "rb") orelse return error.FileOpenFailed;
    defer _ = std.c.fclose(fp);

    var hasher = std.crypto.hash.sha2.Sha512.init(.{});
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = std.c.fread(&buf, 1, buf.len, fp);
        if (n == 0) break;
        hasher.update(buf[0..n]);
    }
    var digest: [64]u8 = undefined;
    hasher.final(&digest);
    const hex_chars = "0123456789abcdef";
    for (digest, 0..) |b, i| {
        out_hex[i * 2] = hex_chars[b >> 4];
        out_hex[i * 2 + 1] = hex_chars[b & 0x0F];
    }
    return out_hex[0..128];
}

pub fn verifyFileDigest(path_z: [*:0]const u8, raw_expected: []const u8) !bool {
    var expected = std.mem.trim(u8, raw_expected, " \t\r\n");
    var force_sha512 = false;
    var force_sha256 = false;
    if (std.mem.startsWith(u8, expected, "sha512:")) {
        force_sha512 = true;
        expected = expected["sha512:".len..];
    } else if (std.mem.startsWith(u8, expected, "sha256:")) {
        force_sha256 = true;
        expected = expected["sha256:".len..];
    }

    if (force_sha512 or expected.len == 128) {
        if (expected.len != 128) return false;
        var actual: [128]u8 = undefined;
        const slice = try computeFileSha512Hex(path_z, &actual);
        return std.ascii.eqlIgnoreCase(slice, expected);
    }
    if (force_sha256 or expected.len == 64) {
        if (expected.len != 64) return false;
        var actual: [64]u8 = undefined;
        const slice = try computeFileSha256Hex(path_z, &actual);
        return std.ascii.eqlIgnoreCase(slice, expected);
    }
    return false;
}

// ============================================================================
// Pure-Zig Streaming `.tar.gz` Reader & Extractor (No std.Io.Threaded)
// ============================================================================

const CFileReader = struct {
    fp: *std.c.FILE,
    buf: [65536]u8 = undefined,
    reader: std.Io.Reader,

    fn init(fp: *std.c.FILE) CFileReader {
        return .{
            .fp = fp,
            .reader = .{
                .vtable = &.{
                    .stream = streamFn,
                },
                .buffer = undefined,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn bindBuffer(self: *CFileReader) void {
        self.reader.buffer = &self.buf;
    }

    fn streamFn(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *CFileReader = @alignCast(@fieldParentPtr("reader", r));
        var tmp: [16384]u8 = undefined;
        const want = @min(tmp.len, limit.toInt() orelse tmp.len);
        if (want == 0) return 0;
        const n = std.c.fread(&tmp, 1, want, self.fp);
        if (n == 0) return error.EndOfStream;
        return try w.write(tmp[0..n]);
    }
};

const CFileWriter = struct {
    fp: *std.c.FILE,
    buf: [32768]u8 = undefined,
    writer: std.Io.Writer,

    fn init(fp: *std.c.FILE) CFileWriter {
        return .{
            .fp = fp,
            .writer = .{
                .vtable = &.{
                    .drain = drainFn,
                },
                .buffer = undefined,
                .end = 0,
            },
        };
    }

    fn bindBuffer(self: *CFileWriter) void {
        self.writer.buffer = &self.buf;
    }

    fn drainFn(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *CFileWriter = @alignCast(@fieldParentPtr("writer", w));
        if (w.end > 0) {
            if (std.c.fwrite(w.buffer.ptr, 1, w.end, self.fp) != w.end) return error.WriteFailed;
            w.end = 0;
        }
        var total: usize = 0;
        if (data.len > 0) {
            for (data[0 .. data.len - 1]) |s| {
                if (s.len > 0) {
                    if (std.c.fwrite(s.ptr, 1, s.len, self.fp) != s.len) return error.WriteFailed;
                    total += s.len;
                }
            }
            const last = data[data.len - 1];
            for (0..splat) |_| {
                if (last.len > 0) {
                    if (std.c.fwrite(last.ptr, 1, last.len, self.fp) != last.len) return error.WriteFailed;
                    total += last.len;
                }
            }
        }
        return total;
    }
};

pub fn sanitizeArchiveRelPath(out_buf: []u8, raw_path: []const u8, strip_components: u32) ![]const u8 {
    var trimmed = std.mem.trim(u8, raw_path, " \t\r\n");
    while (std.mem.startsWith(u8, trimmed, "./")) trimmed = trimmed[2..];
    if (trimmed.len == 0 or trimmed[0] == '/') return error.UnsafeArchivePath;

    var out_len: usize = 0;
    var to_strip = strip_components;
    var it = std.mem.tokenizeScalar(u8, trimmed, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".")) continue;
        if (std.mem.eql(u8, comp, "..")) return error.UnsafeArchivePath;
        if (std.mem.indexOfScalar(u8, comp, '\\') != null) return error.UnsafeArchivePath;
        if (to_strip > 0) {
            to_strip -= 1;
            continue;
        }
        if (out_len > 0) {
            if (out_len + 1 >= out_buf.len) return error.NameTooLong;
            out_buf[out_len] = '/';
            out_len += 1;
        }
        if (out_len + comp.len >= out_buf.len) return error.NameTooLong;
        @memcpy(out_buf[out_len .. out_len + comp.len], comp);
        out_len += comp.len;
    }
    return out_buf[0..out_len];
}

pub fn extractTarReader(
    alloc: std.mem.Allocator,
    tar_reader: *std.Io.Reader,
    dest_dir_z: [*:0]const u8,
    strip_components: u32,
) !usize {
    const dest_dir = std.mem.trimEnd(u8, std.mem.sliceTo(dest_dir_z, 0), "/");
    if (dest_dir.len == 0) return error.FileOpenFailed;
    _ = fs_util.mkdir(dest_dir_z, 0o755);

    var fname_buf: [512]u8 = undefined;
    var link_buf: [512]u8 = undefined;
    var rel_buf: [512]u8 = undefined;

    var it = std.tar.Iterator.init(tar_reader, .{
        .file_name_buffer = &fname_buf,
        .link_name_buffer = &link_buf,
    });

    var count: usize = 0;
    while (try it.next()) |entry| {
        const rel = try sanitizeArchiveRelPath(&rel_buf, entry.name, strip_components);
        if (rel.len == 0) continue;

        switch (entry.kind) {
            .directory => {
                _ = fs_util.mkdirRecursiveInDir(dest_dir, rel);
            },
            .file => {
                if (std.fs.path.dirname(rel)) |parent| {
                    _ = fs_util.mkdirRecursiveInDir(dest_dir, parent);
                }
                var full_buf: [1024]u8 = undefined;
                const full_z = bundle.bufPrintZ(&full_buf, "{s}/{s}", .{ dest_dir, rel }) catch return error.NameTooLong;
                _ = fs_util.unlink(full_z.ptr);
                const fp = std.c.fopen(full_z.ptr, "wb") orelse return error.FileOpenFailed;
                defer _ = std.c.fclose(fp);

                const cw = try alloc.create(CFileWriter);
                defer alloc.destroy(cw);
                cw.* = CFileWriter.init(fp);
                cw.bindBuffer();

                try it.streamRemaining(entry, &cw.writer);
                try cw.writer.flush();

                if (comptime (!is_windows and !is_wasm)) {
                    if ((entry.mode & 0o111) != 0) {
                        _ = c_ext.chmod(full_z.ptr, 0o755);
                    } else {
                        _ = c_ext.chmod(full_z.ptr, 0o644);
                    }
                }
                count += 1;
            },
            .sym_link => {
                if (comptime (!is_windows and !is_wasm)) {
                    if (std.fs.path.dirname(rel)) |parent| {
                        _ = fs_util.mkdirRecursiveInDir(dest_dir, parent);
                    }
                    var full_buf: [1024]u8 = undefined;
                    const full_z = bundle.bufPrintZ(&full_buf, "{s}/{s}", .{ dest_dir, rel }) catch return error.NameTooLong;
                    var target_buf: [512]u8 = undefined;
                    const target_z = bundle.bufPrintZ(&target_buf, "{s}", .{entry.link_name}) catch continue;
                    _ = fs_util.unlink(full_z.ptr);
                    _ = c_ext.symlink(target_z.ptr, full_z.ptr);
                }
                count += 1;
            },
        }
    }
    return count;
}

pub fn extractTarGzFile(
    alloc: std.mem.Allocator,
    tgz_path_z: [*:0]const u8,
    dest_dir_z: [*:0]const u8,
    strip_components: u32,
) !usize {
    const fp = std.c.fopen(tgz_path_z, "rb") orelse return error.FileOpenFailed;
    defer _ = std.c.fclose(fp);

    const cr = try alloc.create(CFileReader);
    defer alloc.destroy(cr);
    cr.* = CFileReader.init(fp);
    cr.bindBuffer();

    const win_buf = try alloc.alloc(u8, std.compress.flate.max_window_len);
    defer alloc.free(win_buf);

    var decomp = std.compress.flate.Decompress.init(&cr.reader, .gzip, win_buf);
    return extractTarReader(alloc, &decomp.reader, dest_dir_z, strip_components);
}

pub fn extractTarGzBytes(
    alloc: std.mem.Allocator,
    tgz_bytes: []const u8,
    dest_dir_z: [*:0]const u8,
    strip_components: u32,
) !usize {
    var in_r = std.Io.Reader.fixed(tgz_bytes);
    const win_buf = try alloc.alloc(u8, std.compress.flate.max_window_len);
    defer alloc.free(win_buf);

    var decomp = std.compress.flate.Decompress.init(&in_r, .gzip, win_buf);
    return extractTarReader(alloc, &decomp.reader, dest_dir_z, strip_components);
}

pub fn listTarGzFileAlloc(alloc: std.mem.Allocator, tgz_path_z: [*:0]const u8) ![]u8 {
    const fp = std.c.fopen(tgz_path_z, "rb") orelse return error.FileOpenFailed;
    defer _ = std.c.fclose(fp);

    const cr = try alloc.create(CFileReader);
    defer alloc.destroy(cr);
    cr.* = CFileReader.init(fp);
    cr.bindBuffer();

    const win_buf = try alloc.alloc(u8, std.compress.flate.max_window_len);
    defer alloc.free(win_buf);

    var decomp = std.compress.flate.Decompress.init(&cr.reader, .gzip, win_buf);
    var fname_buf: [512]u8 = undefined;
    var link_buf: [512]u8 = undefined;
    var it = std.tar.Iterator.init(&decomp.reader, .{
        .file_name_buffer = &fname_buf,
        .link_name_buffer = &link_buf,
    });

    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(alloc);
    while (try it.next()) |entry| {
        try out.appendSlice(alloc, entry.name);
        try out.append(alloc, '\n');
    }
    return out.toOwnedSlice(alloc);
}

// ============================================================================
// External URL / OAuth Browser Launcher
// ============================================================================

const IosUrlOpenJob = struct {
    url_len: usize = 0,
    url_buf: [2048:0]u8 = @splat(0),
};

fn iosOpenUrlMainCallback(ctx: ?*anyopaque) callconv(.c) void {
    const raw = ctx orelse return;
    const job: *IosUrlOpenJob = @ptrCast(@alignCast(raw));
    defer std.heap.c_allocator.destroy(job);
    if (comptime !is_ios) return;

    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);

    const UIApplication = objc.objc_getClass("UIApplication") orelse return;
    const app = objc.msgSend0(UIApplication, objc.id, "sharedApplication") orelse return;

    const bg_sel = objc.sel_registerName("beginBackgroundTaskWithName:expirationHandler:");
    if (objc.msgSend1(app, bool, "respondsToSelector:", bg_sel)) {
        _ = objc.msgSend2(
            app,
            usize,
            "beginBackgroundTaskWithName:expirationHandler:",
            objc.nsString("LightningOAuth"),
            @as(?*anyopaque, null),
        );
    }

    const NSURL = objc.objc_getClass("NSURL") orelse return;
    const ns_url = objc.msgSend1(NSURL, objc.id, "URLWithString:", objc.nsString(&job.url_buf)) orelse return;
    const NSDictionary = objc.objc_getClass("NSDictionary") orelse return;
    const empty_opts = objc.msgSend0(NSDictionary, objc.id, "dictionary") orelse return;

    const open_sel = objc.sel_registerName("openURL:options:completionHandler:");
    if (objc.msgSend1(app, bool, "respondsToSelector:", open_sel)) {
        _ = objc.msgSend3(
            app,
            void,
            "openURL:options:completionHandler:",
            ns_url,
            empty_opts,
            @as(?*anyopaque, null),
        );
    }
}

pub fn isValidExternalHttpUrl(url: []const u8) bool {
    if (url.len < 10 or url.len > 2000) return false;
    if (!std.mem.startsWith(u8, url, "http://") and !std.mem.startsWith(u8, url, "https://")) {
        return false;
    }
    for (url) |ch| {
        if (ch < 0x21 or ch == 0x7F) return false;
    }
    return true;
}

pub fn openExternalUrl(raw_url: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw_url, " \t\r\n");
    if (!isValidExternalHttpUrl(trimmed)) return false;
    if (builtin.is_test) return true;

    if (comptime is_ios) {
        const job = std.heap.c_allocator.create(IosUrlOpenJob) catch return false;
        job.* = .{};
        @memcpy(job.url_buf[0..trimmed.len], trimmed);
        job.url_buf[trimmed.len] = 0;
        job.url_len = trimmed.len;
        apple_dispatch.dispatch_async_f(
            @ptrCast(&apple_dispatch._dispatch_main_q),
            job,
            &iosOpenUrlMainCallback,
        );
        return true;
    } else if (comptime is_macos) {
        const pool = objc.objc_autoreleasePoolPush();
        defer objc.objc_autoreleasePoolPop(pool);
        var url_buf: [2048:0]u8 = @splat(0);
        @memcpy(url_buf[0..trimmed.len], trimmed);
        const NSURL = objc.objc_getClass("NSURL") orelse return false;
        const ns_url = objc.msgSend1(NSURL, objc.id, "URLWithString:", objc.nsString(&url_buf)) orelse return false;
        const NSWorkspace = objc.objc_getClass("NSWorkspace") orelse return false;
        const ws = objc.msgSend0(NSWorkspace, objc.id, "sharedWorkspace") orelse return false;
        return objc.msgSend1(ws, bool, "openURL:", ns_url);
    } else if (comptime (!is_windows and !is_wasm)) {
        var cmd_buf: [2200:0]u8 = @splat(0);
        const cmd = std.fmt.bufPrint(cmd_buf[0 .. cmd_buf.len - 1], "xdg-open '{s}' >/dev/null 2>&1 &", .{trimmed}) catch return false;
        cmd_buf[cmd.len] = 0;
        if (fs_util.popen(@ptrCast(cmd.ptr), "r")) |fp| {
            _ = fs_util.pclose(fp);
            return true;
        }
        return false;
    } else {
        return false;
    }
}

// ============================================================================
// Unit Tests
// ============================================================================

test "http_fetch: SHA-256 and SHA-512 digest verification" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [512]u8 = undefined;
    const root_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &root_buf);
    const root_abs = root_buf[0..root_len];

    var file_z: [512:0]u8 = @splat(0);
    const target_z = fs_util.resolvePathInDirZ(root_abs, "digest_sample.txt", &file_z).?;
    const body = "lightning-http-fetch-digest-test\n";
    try std.testing.expect(fs_util.writeRawFileZ(target_z.ptr, body));

    var h256: [64]u8 = undefined;
    var h512: [128]u8 = undefined;
    const s256 = try computeFileSha256Hex(target_z.ptr, &h256);
    const s512 = try computeFileSha512Hex(target_z.ptr, &h512);

    var expected_256: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(body, &expected_256, .{});
    const exp_hex_256 = std.fmt.bytesToHex(expected_256, .lower);
    try std.testing.expectEqualStrings(&exp_hex_256, s256);

    var expected_512: [64]u8 = undefined;
    std.crypto.hash.sha2.Sha512.hash(body, &expected_512, .{});
    const exp_hex_512 = std.fmt.bytesToHex(expected_512, .lower);
    try std.testing.expectEqualStrings(&exp_hex_512, s512);

    try std.testing.expect(try verifyFileDigest(target_z.ptr, s256));
    try std.testing.expect(try verifyFileDigest(target_z.ptr, s512));

    var prefixed_buf: [80]u8 = undefined;
    const prefixed = try std.fmt.bufPrint(&prefixed_buf, "sha256:{s}", .{s256});
    try std.testing.expect(try verifyFileDigest(target_z.ptr, prefixed));

    var bad_256 = h256;
    bad_256[0] = if (bad_256[0] == 'a') 'b' else 'a';
    try std.testing.expect(!(try verifyFileDigest(target_z.ptr, &bad_256)));
}

test "http_fetch: pure-Zig tar.gz extraction and path traversal protection" {
    const alloc = std.testing.allocator;

    // Build an uncompressed tar archive with `bin/hello.txt` (0o755)
    var tar_alloc = std.Io.Writer.Allocating.init(alloc);
    defer tar_alloc.deinit();

    var tw: std.tar.Writer = .{ .underlying_writer = &tar_alloc.writer };
    try tw.writeDir("bin", .{ .mode = 0o755 });
    const file_payload = "#!/bin/sh\necho hi\n";
    var payload_reader = std.Io.Reader.fixed(file_payload);
    try tw.writeFileStream("bin/hello.txt", file_payload.len, &payload_reader, .{ .mode = 0o755 });
    try tw.finishPedantically();

    // Compress the tar bytes to `.tar.gz` in memory
    var gz_alloc = std.Io.Writer.Allocating.init(alloc);
    defer gz_alloc.deinit();

    const comp_buf = try alloc.alloc(u8, std.compress.flate.max_window_len);
    defer alloc.free(comp_buf);
    // Ensure underlying writer buffer has > 8 bytes capacity before Compress.init
    try gz_alloc.ensureUnusedCapacity(4096);
    var comp = try std.compress.flate.Compress.init(&gz_alloc.writer, comp_buf, .gzip, .level_1);
    try comp.writer.writeAll(tar_alloc.written());
    try comp.finish();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [512]u8 = undefined;
    const root_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &root_buf);
    const root_abs = root_buf[0..root_len];

    var dest_z: [512:0]u8 = @splat(0);
    _ = fs_util.resolvePathInDirZ(root_abs, "unpacked", &dest_z);
    const extracted_count = try extractTarGzBytes(alloc, gz_alloc.written(), &dest_z, 0);
    try std.testing.expectEqual(@as(usize, 1), extracted_count);

    var extracted_file_z: [512:0]u8 = @splat(0);
    const ex_z = fs_util.resolvePathInDirZ(root_abs, "unpacked/bin/hello.txt", &extracted_file_z).?;
    const got = try bundle.readFileAllocZ(alloc, ex_z.ptr);
    defer alloc.free(got);
    try std.testing.expectEqualStrings(file_payload, got);

    // Path traversal sanitization must reject parent escapes and leading slashes
    var sbuf: [256]u8 = undefined;
    try std.testing.expectError(error.UnsafeArchivePath, sanitizeArchiveRelPath(&sbuf, "../etc/passwd", 0));
    try std.testing.expectError(error.UnsafeArchivePath, sanitizeArchiveRelPath(&sbuf, "foo/../../bar", 0));
    try std.testing.expectError(error.UnsafeArchivePath, sanitizeArchiveRelPath(&sbuf, "/etc/passwd", 0));
    try std.testing.expectEqualStrings("hello.txt", try sanitizeArchiveRelPath(&sbuf, "./bin/hello.txt", 1));
}

test "http_fetch: file:// fetch and loopback HTTP NSURLSession transfer" {
    if (!@import("app_options").system_tests) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [512]u8 = undefined;
    const root_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &root_buf);
    const root_abs = root_buf[0..root_len];

    var src_z: [512:0]u8 = @splat(0);
    const sz = fs_util.resolvePathInDirZ(root_abs, "local_src.txt", &src_z).?;
    try std.testing.expect(fs_util.writeRawFileZ(sz.ptr, "hello-file-url"));

    var file_url_buf: [600]u8 = undefined;
    const file_url = try std.fmt.bufPrint(&file_url_buf, "file://{s}", .{sz});
    var resp = try fetchBytesAlloc(alloc, file_url, .{}, .{});
    defer resp.deinit();
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expectEqualStrings("hello-file-url", resp.body);

    try std.testing.expect(isValidExternalHttpUrl("https://auth.openai.com/oauth/authorize?foo=bar"));
    try std.testing.expect(!isValidExternalHttpUrl("javascript:alert(1)"));
    try std.testing.expect(openExternalUrl("https://example.com"));

    if (comptime is_apple) {
        // Spin up a tiny loopback TCP HTTP server on macOS to exercise real NSURLSession delegate transport
        const posix_net = struct {
            const sockaddr_in = extern struct {
                sin_len: u8 = @sizeOf(@This()),
                sin_family: u8 = 2, // AF_INET
                sin_port: u16 = 0,
                sin_addr: u32 = 0,
                sin_zero: [8]u8 = @splat(0),
            };
            extern "c" fn socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
            extern "c" fn bind(fd: c_int, addr: *const sockaddr_in, len: u32) c_int;
            extern "c" fn listen(fd: c_int, backlog: c_int) c_int;
            extern "c" fn getsockname(fd: c_int, addr: *sockaddr_in, len: *u32) c_int;
            extern "c" fn accept(fd: c_int, addr: ?*anyopaque, len: ?*u32) c_int;
        };

        const srv_fd = posix_net.socket(2, 1, 0);
        try std.testing.expect(srv_fd >= 0);
        defer fs_util.closeRaw(srv_fd);

        var sin = posix_net.sockaddr_in{ .sin_addr = std.mem.nativeToBig(u32, 0x7F000001), .sin_port = 0 };
        try std.testing.expectEqual(@as(c_int, 0), posix_net.bind(srv_fd, &sin, @sizeOf(posix_net.sockaddr_in)));
        try std.testing.expectEqual(@as(c_int, 0), posix_net.listen(srv_fd, 4));

        var namelen: u32 = @sizeOf(posix_net.sockaddr_in);
        try std.testing.expectEqual(@as(c_int, 0), posix_net.getsockname(srv_fd, &sin, &namelen));
        const port = std.mem.bigToNative(u16, sin.sin_port);

        const ServerCtx = struct {
            fd: c_int,
            fn run(ctx: @This()) void {
                const cli = posix_net.accept(ctx.fd, null, null);
                if (cli < 0) return;
                defer fs_util.closeRaw(cli);
                var rbuf: [1024]u8 = undefined;
                _ = std.c.read(cli, &rbuf, rbuf.len);
                const reply = "HTTP/1.1 200 OK\r\nContent-Length: 14\r\nConnection: close\r\n\r\nnsurl-ok-bytes";
                _ = fs_util.writeAllRaw(cli, reply);
            }
        };

        const t = try std.Thread.spawn(.{ .stack_size = 2 * 1024 * 1024 }, ServerCtx.run, .{ServerCtx{ .fd = srv_fd }});
        defer t.join();

        var http_url_buf: [128]u8 = undefined;
        const http_url = try std.fmt.bufPrint(&http_url_buf, "http://127.0.0.1:{d}/manifest.json", .{port});
        var http_resp = try fetchBytesAlloc(alloc, http_url, .{ .timeout_secs = 10.0 }, .{});
        defer http_resp.deinit();
        try std.testing.expectEqual(@as(u16, 200), http_resp.status_code);
        try std.testing.expectEqualStrings("nsurl-ok-bytes", http_resp.body);
    }
}
