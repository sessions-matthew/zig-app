//! `zig-high` Freestanding Core (`zhigh_core`) — Zero-Allocation, Zero-OS, Zero-Libc Subset.
//!
//! Safe for bare-metal / RTOS targets (`riscv32-freestanding-none`, `thumb-freestanding-eabi`,
//! `cortex_m33`, etc.) with static-only SRAM:
//! - `coro`: Stackless state-machine coroutines & generators (`Coro`, `Generator`, `StepCtx`, `Poll`, `makeCoro`, `unfold`, `gen`)
//! - `dod`: Fixed-capacity POD `OrderedRing(T, Cap)`
//! - `seq` / `collections`: Lazy zero-alloc `Sequence` pipelines & `combinators`
//! - `func` / `op`: Zero-alloc pipeline combinators (`gt`, `lt`, `field`, etc.)
//! - `scan`: Zero-alloc slice & line-span scanning

pub const config = @import("config");
pub const func = @import("func");
pub const op = func.op;
pub const collections = @import("collections");
pub const Sequence = collections.Sequence;
pub const seq = collections.seq;
pub const combinators = collections.combinators;
pub const coro = @import("coro");
pub const CoroStatus = coro.CoroStatus;
pub const Poll = coro.Poll;
pub const StepCtx = coro.StepCtx;
pub const Coro = coro.Coro;
pub const Generator = coro.Generator;
pub const makeCoro = coro.makeCoro;
pub const unfold = coro.unfold;
pub const gen = coro.gen;
pub const OrderedRing = @import("dod").OrderedRing;
pub const scan = @import("scan");
