//! Headless Benchmark & Profiler Runner for the Userspace `aarch64-linux-musl` VM (`src/platform/linux_vm_bench.zig`).
//!
//! Run via:
//!   zig build bench-linux-vm -Doptimize=ReleaseFast
//!   zig build bench-linux-vm
//!
//! Benchmarks:
//!   0. raw_micro_loop      (5M synthetic AArch64 loop insns matching `[11. Linux ARM64 VM]`)
//!   1. call_stack_frames   (deep non-inlined prologues/epilogues, stack traffic, LDUR/STUR, RET)
//!   2. large_code_dispatch (512 comptime handlers >48KB .text + incremental mprotect heap commits)
//!   3. alu_atomics_branch  (shifted-reg ALU, bitfields, csel, tbz/tbnz, scaled index, LDAR/STLR)
//!   4. neon_json_simd      (16B NEON SIMD JSON scanner + AES/PMULL crypto)
//!   5. libc_mem_ops        (musl bulk memcpy, overlapping memmove, memset, memcmp, strlen)
//!   6. epoll_pipe_rpc      (non-blocking pipe2 + eventfd2 + epoll_pwait + std.Thread RPC)

const std = @import("std");
const platform = @import("platform");

const vm = platform.linux_arm64_vm;
const profiler = platform.profiler;
const VmProfileStats = vm.VmProfileStats;

const BenchResult = struct {
    name: []const u8,
    rc: i32,
    median_ms: f64,
    mips: f64,
    ns_per_inst: f64,
    stats: VmProfileStats.Snapshot,
};

fn buildRawMicroElf(alloc: std.mem.Allocator) ![]u8 {
    const text_off: usize = 0x1000;
    const total_sz: usize = 0x2100;
    const elf = try alloc.alloc(u8, total_sz);
    @memset(elf, 0);

    @memcpy(elf[0..4], "\x7FELF");
    elf[4] = 2;
    elf[5] = 1;
    elf[6] = 1;
    std.mem.writeInt(u16, elf[16..18], 2, .little); // ET_EXEC
    std.mem.writeInt(u16, elf[18..20], 183, .little); // EM_AARCH64
    std.mem.writeInt(u32, elf[20..24], 1, .little);
    std.mem.writeInt(u64, elf[24..32], 0x401000, .little); // e_entry
    std.mem.writeInt(u64, elf[32..40], 64, .little); // e_phoff
    std.mem.writeInt(u16, elf[52..54], 64, .little);
    std.mem.writeInt(u16, elf[54..56], 56, .little);
    std.mem.writeInt(u16, elf[56..58], 1, .little);

    const ph = elf[64..120];
    std.mem.writeInt(u32, ph[0..4], 1, .little); // PT_LOAD
    std.mem.writeInt(u32, ph[4..8], 7, .little); // RWX
    std.mem.writeInt(u64, ph[8..16], text_off, .little);
    std.mem.writeInt(u64, ph[16..24], 0x401000, .little);
    std.mem.writeInt(u64, ph[24..32], 0x401000, .little);
    std.mem.writeInt(u64, ph[32..40], total_sz - text_off, .little);
    std.mem.writeInt(u64, ph[40..48], 0x4000, .little);
    std.mem.writeInt(u64, ph[48..56], 0x1000, .little);

    const loop_insns = [_]u32{
        0xD284_0001, // mov x1, #0x2000
        0xF2A0_0801, // movk x1, #0x40, lsl #16
        0xD294_2402, // mov x2, #0xa120
        0xF2A0_00E2, // movk x2, #0x7, lsl #16 -> 500_000
        0xD280_0003, // mov x3, #0
        0xD280_0008, // mov x8, #0
        0x9100_0463, // add x3, x3, #1
        0xD240_0064, // eor x4, x3, #1
        0xD37D_F084, // lsl x4, x4, #3
        0xF900_0424, // str x4, [x1, #8]
        0xF940_0425, // ldr x5, [x1, #8]
        0xA901_1424, // stp x4, x5, [x1, #16]
        0xA941_1C26, // ldp x6, x7, [x1, #16]
        0x9AC6_5D08, // crc32cx w8, w8, x6
        0xF100_0442, // subs x2, x2, #1
        0x54FF_FEE1, // b.ne -36
        0xD280_0000, // mov x0, #0
        0xD280_0BC8, // mov x8, #94 (exit_group)
        0xD400_0001, // svc #0
    };
    for (loop_insns, 0..) |insn, idx| {
        std.mem.writeInt(u32, elf[text_off + idx * 4 ..][0..4], insn, .little);
    }
    return elf;
}

fn benchRawLoop(elf: []const u8) BenchResult {
    var stats = VmProfileStats{};
    // 1 warmup
    _ = vm.runBytesSynchronous(elf, .{ .exe_path = "/tmp/vm_raw_bench" });

    var times_ns: [3]u64 = undefined;
    var rc: i32 = 0;
    var last_snap: VmProfileStats.Snapshot = undefined;
    for (0..3) |r| {
        stats.reset();
        const t0 = profiler.nowNs();
        rc = vm.runBytesSynchronous(elf, .{
            .exe_path = "/tmp/vm_raw_bench",
            .profile_out = &stats,
        });
        times_ns[r] = @max(@as(u64, 1), profiler.nowNs() - t0);
        last_snap = stats.snapshot();
    }
    std.mem.sort(u64, &times_ns, {}, std.sort.asc(u64));
    const med_ns = times_ns[1];
    const insns = @max(@as(u64, 1), last_snap.total_insns);
    return .{
        .name = "raw_micro_loop",
        .rc = rc,
        .median_ms = @as(f64, @floatFromInt(med_ns)) / 1_000_000.0,
        .mips = (@as(f64, @floatFromInt(insns)) * 1000.0) / @as(f64, @floatFromInt(med_ns)),
        .ns_per_inst = @as(f64, @floatFromInt(med_ns)) / @as(f64, @floatFromInt(insns)),
        .stats = last_snap,
    };
}

fn benchGuestFile(name: []const u8, path: []const u8, timed_runs: usize) BenchResult {
    var stats = VmProfileStats{};
    // 1 warmup
    _ = vm.runFileSynchronous(.{ .exe_path = path });

    const runs = @min(@max(timed_runs, 1), 15);
    var times_ns: [15]u64 = undefined;
    var rc: i32 = 0;
    var last_snap: VmProfileStats.Snapshot = undefined;
    for (0..runs) |r| {
        stats.reset();
        const t0 = profiler.nowNs();
        rc = vm.runFileSynchronous(.{
            .exe_path = path,
            .profile_out = &stats,
        });
        times_ns[r] = @max(@as(u64, 1), profiler.nowNs() - t0);
        last_snap = stats.snapshot();
    }
    std.mem.sort(u64, times_ns[0..runs], {}, std.sort.asc(u64));
    const med_ns = times_ns[runs / 2];
    const insns = @max(@as(u64, 1), last_snap.total_insns);
    return .{
        .name = name,
        .rc = rc,
        .median_ms = @as(f64, @floatFromInt(med_ns)) / 1_000_000.0,
        .mips = (@as(f64, @floatFromInt(insns)) * 1000.0) / @as(f64, @floatFromInt(med_ns)),
        .ns_per_inst = @as(f64, @floatFromInt(med_ns)) / @as(f64, @floatFromInt(insns)),
        .stats = last_snap,
    };
}

fn printResult(r: BenchResult) void {
    const insns_f = @as(f64, @floatFromInt(@max(@as(u64, 1), r.stats.total_insns)));
    const generic_pct = (@as(f64, @floatFromInt(r.stats.generic_fallbacks)) * 100.0) / insns_f;
    std.debug.print(
        "{s:<22} rc={d:<2}  {d:8.2} ms  {d:7.1} MIPS ({d:5.2} ns/i)  insns={d:<9} blk={d:<8} dec_miss={d:<7} chain={d:<8} gen={d:5.1}%  tlb_w={d:<6} sym={d:<5} sys={d}\n",
        .{
            r.name,
            r.rc,
            r.median_ms,
            r.mips,
            r.ns_per_inst,
            r.stats.total_insns,
            r.stats.blocks_executed,
            r.stats.block_decodes,
            r.stats.block_chain_hits,
            generic_pct,
            r.stats.tlb_slow_walks,
            r.stats.sym_hook_calls,
            r.stats.syscalls,
        },
    );
}

pub fn main(init: std.process.Init) !void {
    const alloc = std.heap.c_allocator;

    var filter: ?[]const u8 = null;
    var run_elf_idx: ?usize = null;
    var repeat: usize = 1;
    const args = try init.minimal.args.toSlice(alloc);
    defer alloc.free(args);
    var ai: usize = 1;
    while (ai < args.len) : (ai += 1) {
        if (std.mem.eql(u8, args[ai], "--filter") and ai + 1 < args.len) {
            ai += 1;
            filter = args[ai];
        } else if (std.mem.eql(u8, args[ai], "--repeat") and ai + 1 < args.len) {
            ai += 1;
            repeat = std.fmt.parseInt(usize, args[ai], 10) catch 1;
        } else if (std.mem.eql(u8, args[ai], "--run-elf") and ai + 1 < args.len) {
            run_elf_idx = ai + 1;
            break;
        }
    }

    if (run_elf_idx) |elf_i| {
        _ = platform.agent_pkg.ensureLinuxRootfs();
        const elf_path = args[elf_i];
        var argv_buf: [32][]const u8 = undefined;
        const argc = @min(args.len - elf_i, argv_buf.len);
        for (0..argc) |k| argv_buf[k] = args[elf_i + k];

        var stats = VmProfileStats{};
        const t0 = profiler.nowNs();
        const rc = vm.runFileSynchronous(.{
            .exe_path = elf_path,
            .argv = argv_buf[0..argc],
            .envp = &.{ "HOME=/tmp", "TMPDIR=/tmp", "PATH=/usr/bin:/bin" },
            .profile_out = &stats,
        });
        const elapsed_ns = @max(@as(u64, 1), profiler.nowNs() - t0);
        const snap = stats.snapshot();
        const insns = @max(@as(u64, 1), snap.total_insns);
        printResult(.{
            .name = std.fs.path.basename(elf_path),
            .rc = rc,
            .median_ms = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000.0,
            .mips = (@as(f64, @floatFromInt(insns)) * 1000.0) / @as(f64, @floatFromInt(elapsed_ns)),
            .ns_per_inst = @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, @floatFromInt(insns)),
            .stats = snap,
        });
        if (rc != 0) return error.BenchmarkFailed;
        return;
    }

    const GuestCase = struct { name: []const u8, path: []const u8 };
    const cases = [_]GuestCase{
        .{ .name = "call_stack_frames", .path = "zig-out/linux-vm-bench/call_stack_frames" },
        .{ .name = "large_code_dispatch", .path = "zig-out/linux-vm-bench/large_code_dispatch" },
        .{ .name = "alu_atomics_branch", .path = "zig-out/linux-vm-bench/alu_atomics_branch" },
        .{ .name = "neon_json_simd", .path = "zig-out/linux-vm-bench/neon_json_simd" },
        .{ .name = "libc_mem_ops", .path = "zig-out/linux-vm-bench/libc_mem_ops" },
        .{ .name = "epoll_pipe_rpc", .path = "zig-out/linux-vm-bench/epoll_pipe_rpc" },
    };

    const raw_elf = try buildRawMicroElf(alloc);
    defer alloc.free(raw_elf);

    std.debug.print("\n================================================================================\n", .{});
    std.debug.print("  LIGHTNING AARCH64-LINUX-MUSL VM PROFILE SUITE (median of 3 timed runs)\n", .{});
    std.debug.print("================================================================================\n", .{});

    var rep: usize = 0;
    while (rep < repeat) : (rep += 1) {
        if (filter == null or std.mem.indexOf(u8, "raw_micro_loop", filter.?) != null) {
            const res = benchRawLoop(raw_elf);
            if (rep == 0) printResult(res);
            if (res.rc != 0) return error.BenchmarkFailed;
        }
        for (cases) |c| {
            if (filter) |f| {
                if (std.mem.indexOf(u8, c.name, f) == null) continue;
            }
            const res = benchGuestFile(c.name, c.path, 3);
            if (rep == 0) printResult(res);
            if (res.rc != 0) return error.BenchmarkFailed;
        }
    }
    std.debug.print("================================================================================\n\n", .{});
}
