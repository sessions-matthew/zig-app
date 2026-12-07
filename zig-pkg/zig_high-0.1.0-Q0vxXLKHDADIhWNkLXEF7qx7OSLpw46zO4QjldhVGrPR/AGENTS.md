# AGENTS.md — Contributor & Agent Guide for `zig-high`

This document defines the architectural invariants and toolchain conventions for `zig-high` (`zhigh`).

## 1. Core Architectural Invariants

1. **Zero Rust Policy (Pure Zig + Optional C99/C11 Libraries Only)**:
   - Never introduce Rust crates, `cargo`, or `.rs` FFI wrappers into `zig-high`.
   - All native extensions must be either pure Zig 0.17 or battle-tested C99/C11 libraries (`bdwgc`, `mimalloc`, `utf8proc`, `pcre2`, and in the future `llhttp` for HTTP) compiled directly by Zig's build system (`addCSourceFile` / `addCSourceFiles`) via lazy `build.zig.zon` dependencies.
2. **Data-Oriented Design & Anti-OOP Discipline**:
   - Prefer contiguous arrays, Struct-of-Arrays (`Table(Row)`), generational handles (`Pool(T)` / `Handle(T)`), interned symbols (`InternPool` / global `sym()` / `Symbol`), and compile-time iterators (`Sequence`) over Java-style inheritance, vtable `Object` boxing, or `Any` soup.
   - Keep value types compact (`String` is strictly 24 bytes with 23-byte Small-String Optimization).
3. **Strictly Enforced `ContextMode` (`-Dcontext=ambient|explicit`) & `OomMode` (`-Doom=panic|error`)**:
   - Public domain constructors and allocating/async methods must expose **one** active signature matching `config.context_mode`:
     - `.ambient`: zero allocator/`std.Io` boilerplate arguments; reads `runtime.defaultAllocator()`, `runtime.atomicAllocator()`, or `runtime.defaultIo()`. Defaults to `-Doom=panic` (`config.OomResult(T)` unwraps OOM panics so fluent chains require no `try`).
     - `.explicit`: explicit `std.mem.Allocator` / `std.Io` required; calling unconfigured `.ambient` entry points fails at compile time. Defaults to `-Doom=error` (`Allocator.Error!T`).
   - Internal helpers should use `*WithAlloc` / `*Fallible` functions so internal calls never `try` an unwrapped `OomResult` in `.panic` mode.
4. **Zero-Init Standard Zig Modules (`src/runtime/root.zig`, `build.zig`)**:
   - `runtime.defaultIo()` and `bdwgc` lazily initialize in a thread-safe atomic manner on first use and register `atexit` shutdown, so standard Zig executables importing `const zhigh = @import("zhigh");` with plain `pub fn main() void` / `!void` work without explicit `runtime.init`.
   - Export `"zhigh"` (plus `"zig_high"` / `"zigh"` aliases) and focused submodules (`"dod"`, `"str"`, etc.) from `build.zig` so downstream code compiles through standard `b.addExecutable` / `b.addTest` without custom source preprocessors.
5. **GC Atomic vs Scannable Dispatch (`src/mem/contracts.zig`)**:
   - Under `-Dmem=gc` (`bdwgc`), always route pointer-free allocations (`String` heap buffers, `Table(Particle)` columns, `List(f32)`, `InternPool` bytes) through `runtime.atomicAllocator()` (`GC_malloc_atomic`), and pointer-containing structures (`List(String)`, `Chan(String)`, `Regex` finalizer holders) through `runtime.defaultAllocator()` (`GC_malloc`).
6. **Mandatory GC Thread Registration on Worker Threads**:
   - Any code spawning OS threads or tasks via `std.Io` (`WaitGroup`, `ErrGroup`, `Select`, `Promise`, `go`) must invoke `runtime.onThreadEnter()` as its first operation so Boehm GC registers the thread stack base.
7. **Zig 0.17 Conventions**:
   - Standard executables use `pub fn main() void`, `pub fn main() !void`, or `pub fn main(init: std.process.Init) !void`.
   - Containers use unmanaged `std.ArrayList(T) = .empty`, `std.ArrayHashMapUnmanaged`, `std.MultiArrayList`, and `std.Io`.
   - Always pass `-fno-sanitize=undefined` to third-party C libraries compiled by `zig cc` (`bdwgc` requires `-DNO_EXECUTE_PERMISSION` on Darwin/macOS).

## 2. Verification Commands

```bash
# Run all test suites (ambient+gc+panic, explicit+std+error, mimalloc+zig, pure-zig zero-C, spatial, ergonomics)
zig build test --summary all

# Test -Doom=error in ambient mode and -Doom=panic
zig build test -Dcontext=ambient -Doom=error --summary all
zig build test -Dcontext=ambient -Doom=panic --summary all

# Run examples (zero-init, stackless coroutines, batteries showcase, & Zig std/lib interop)
zig build run-dod
zig build run-concurrency
zig build run-coro
zig build run-batteries
zig build run-closures
zig build run-interop

# Generate documentation (`zig-out/docs/index.html`, `api.md`) & run guide doctests
zig build docs --summary all
zig build test-docs --summary all

# Optional patched compiler (`0.17.0+zhigh`) build & extension verification
./compiler/build_fork.sh
./compiler/out/bin/zig build run-extensions
./compiler/out/bin/zig build run-ext-all
./compiler/out/bin/zig build test-docs --summary all
./compiler/out/bin/zig build test --summary all
```
