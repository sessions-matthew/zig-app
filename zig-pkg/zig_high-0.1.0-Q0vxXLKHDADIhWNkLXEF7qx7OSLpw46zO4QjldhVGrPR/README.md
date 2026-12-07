# zig-high (`zhigh`) — High-Level & Data-Oriented Zig 0.17 Library

macOS GC builds use Boehm's large configuration (8,192 root ranges) and a
16,384-entry initial mark stack to accommodate native AppKit/Metal frameworks.

`zig-high` brings Go/Kotlin/TypeScript-level developer ergonomics to **Zig 0.17.0** with **Data-Oriented Design (DOD)**, zero OOP class hierarchies, modular compile-time feature flags, and **zero Rust dependencies**.

Import **`const zhigh = @import("zhigh");`** in any normal Zig program (`b.addExecutable` / `b.addTest`) for **zero `runtime.init`, zero `.init()`, and zero `try`-nesting on allocations** in default ambient+panic mode — or configure `-Dcontext=explicit -Doom=error` for explicit allocator/`std.Io` control.

> See [docs/guide.md](docs/guide.md) for the concise feature tour, or generate local HTML & API docs with `zig build docs` (outputs `zig-out/docs/index.html` and `zig-out/docs/api.md`) and verify guide examples via `zig build test-docs`.

---

## 1. Module & Ergonomics Overview

| Module / Feature | Responsibility | Key Types & Helpers |
| :--- | :--- | :--- |
| **`zhigh.prelude`** | Zero-Init Top-Level Factories | `str`, `fmt`, `re`, `mustRe`, `sym`, `listOf`, `mapOf`, `setOf`, `chan`, `go`, `waitAll`, `select`, `all`, `println`, `print`, `printfln`. |
| **`zhigh.config`** | Build-Time Feature Flags | `ContextMode` (`ambient`/`explicit`), `OomMode` (`panic`/`error`), `MemBackend` (`gc`/`mimalloc`/`std`), `UnicodeBackend`, `RegexBackend`. |
| **`zhigh.runtime`** | Lazy Auto-Boot & Lifecycle | Thread-safe lazy `std.Io.Threaded` & Boehm GC init, `atexit` shutdown, background `go` group (`waitAll`), optional `app(runFn)`. |
| **`zhigh.mem`** | Memory, GC & Smart Pointers | Boehm GC (`bdwgc` v8.2.12 via `GC_malloc` + `GC_malloc_atomic` for pointer-free data), `mimalloc` v2.1.9, `std`, `Arc(T)`/`WeakArc(T)`, `Rc(T)`, `ScopedArena`. |
| **`zhigh.str`** | 24-Byte SSO Strings & Unicode | 24-byte value-type `String` (<=23 bytes inline, zero heap alloc), `StringBuilder`, `utf8proc` v2.12.0 (`NFC`/`NFD`/`NFKC`/`NFKD`, casing, graphemes, width) or pure-Zig fallback. |
| **`zhigh.regex`** | Regular Expressions | `PCRE2` 10.47 (UTF-8 + UCP + named captures + GC finalizers) or pure-Zig linear-time `PikeVM` fallback. |
| **`zhigh.func` / `zhigh.op`** | 16B GC Closures & Combinators | Direct `struct { pub fn _(...) }{}` lambdas, unpacked tuple `bind` & partial app, 16-byte inferred `closure` / `Fn`, `zhigh.box` shared cells, `borrowFn`, `fnOf`, and fluent `op` (`.and_()`, `.or_()`, `.then()`, `ascBy`/`descBy`). |
| **`zhigh.collections`** | Kotlin Pipelines & Combinators | `List(T)` (`map`, `filter`, `forEach`, `retain`, `sortWith`), dense `Map(K, V)`, `Set(T)`, lazy `seq`, and `zhigh.op` combinators. |
| **`zhigh.dod`** | Data-Oriented Design Primitives | Comptime SoA `Table(Row)` (`column(.field)`), generational `Pool(T)` + 64-bit `Handle(T)`, local `InternPool`, and global thread-safe `sym("...")` (`Symbol`). |
| **`zhigh.sync`** | Go/Kotlin OS-Thread Concurrency | `WaitGroup` (`closeWhenDone`), `ErrGroup`, `Chan(T)`, expression `select(...)`, tuple `all(...)`, `Promise`/`Future(T)`, `go(...)`/`waitAll()`. |
| **`zhigh.coro`** | Stackless Coroutines & Micro-Scheduler | Zero-alloc `Coro` / `Generator` (`unfold`, `gen`, `makeCoro`, `StepCtx`, `.seq()`), cooperative single-thread `Scheduler` (`yieldNext`, `sleepMs`, `awaitTask`), `AsyncQueue(T)`, `Oneshot(T)`. |
| **`zhigh.errors`** | Thread-Local Error Context | `fail`, `failAt`, `wrap`, `lastError`, `rootCause`, `frames`, `clearError`, `traceString` — zero-heap contextual error chains atop Zig error unions. |
| **`zhigh.time`** | Clocks, Durations & ISO-8601 UTC | `Duration` (`parse("1h30m")`, `"250ms"`), monotonic `Instant` & `Stopwatch`, proleptic Gregorian UTC `DateTime` with RFC-3339/ISO-8601 parsing & formatting. |
| **`zhigh.json`** | JS/jq/Serde-Level JSON & JSONC | `zhigh.j(.{...})`, `.field().idx()`, `.query("users[0].email")`, `.setPath()`, `.merge()`, `.to(T)`, auto `camelCase`<->`snake_case`, `json_meta`, JSONC comments/trailing commas, `line:col` errors, `readFile`/`writePrettyFile`, NDJSON `lines().seq()`. |
| **`zhigh.fs` / `path` / `proc`** | Filesystem, Paths & Subprocesses | `readText`, `writeText`, `appendText`, `listDir`, lazy `lines().seq()`, `path.join` / `normalize`, and `proc.run` (`CommandResult`). |
| **`zhigh.cli` / `env`** | Comptime CLI Flags & Env | Struct-driven `cli.parse` / `cli.parseSlice` / `cli.helpText` (kebab-case, shorts, defaults, rich errors) plus `env.get` / `env.args`. |
| **`zhigh.http`** | Pure-Zig HTTP Router, Client & Server | Table-driven `Router` (`:param`, `*wildcard`, query, `.json`, error mapping), `Server.listen` / `.serve`, and `http.get` / `post` / `postJson`. |

---

## 2. Project Architecture

```text
zig-high/
├── build.zig                    # Lazy C libs, -Dcontext/-Doom/-Dmem/-Dunicode/-Dregex, standard exe/test wiring
├── build.zig.zon                # Zig 0.17 manifest with lazy C dependencies (zero Rust)
├── compiler/                    # Optional Zig 0.17.0+zhigh fork patch & build_fork.sh (Homebrew LLVM link)
├── tests/ergonomics_test.zig    # Ergonomics & std/module interop test suite (`test-ergonomics`)
├── examples/
│   ├── libs/spatial.zig         # Pure-Zig SIMD @Vector spatial module (zero zig-high deps)
│   ├── dod_pipeline.zig         # Zero-init DOD + String/Regex/Sequence example (`zhigh.*`)
│   ├── go_concurrency.zig       # Zero-init Chan/WaitGroup/Select/Promise example (`zhigh.*`)
│   ├── stackless_coro.zig       # Zero-init stackless generators + single-thread Scheduler example
│   ├── batteries_app.zig        # CLI, Time, FS, Proc, JSON, Errors & loopback HTTP example
│   ├── closures_and_lambdas.zig # `zhigh.op`, `lam`, `bind`, escaping `Fn`/`closure`, `allFn`, Router closures
│   ├── zig_interop.zig          # Standard Zig interop: std + @import("spatial") + zhigh + dod
│   ├── compiler_extensions.zig  # `0.17.0+zhigh` tour: arrow/block lambdas, `zhigh.box`/`toFn`, currying, `f(x)`, `?.`
│   ├── ext_data_pipeline.zig    # Extended compiler DOD Table + Regex + Sequence + `groupBy`/`associateBy` + `?.`
│   ├── ext_concurrency.zig      # Extended compiler `WaitGroup.goFn`, `Chan`, `allFn`, `Promise.spawnFn`, `ErrGroup`
│   └── ext_web_service.zig      # Extended compiler inline-closure HTTP `Router` + `Server` + JSON + `?.`
└── src/
    ├── root.zig                 # Umbrella root (`zhigh` / `zig_high` / `zigh`)
    ├── prelude.zig              # Top-level type-inferred factories (`str`, `listOf`, `mapOf`, etc.)
    ├── print.zig                # Thread-safe variadic `print` / `println` / `printfln`
    ├── config/root.zig          # ContextMode, OomMode (`OomResult`, `unwrapOom`), backend flags
    ├── runtime/root.zig         # Lazy thread-safe auto-boot, `defaultEnviron`, `atexit` drain, `app`
    ├── mem/                     # contracts.zig, arc.zig, arena.zig, backends/{bdwgc,mimalloc,std_alloc}.zig
    ├── str/                     # sso.zig, backends/{utf8proc,zig_unicode}.zig, root.zig
    ├── regex/                   # backends/{pcre2,pikevm}.zig, root.zig
    ├── func/                    # traits.zig, bind.zig (`lam`/`bind`), closure.zig (`Fn`/`closure`), op.zig
    ├── collections/             # traits.zig, list.zig, map.zig, set.zig, seq.zig (re-exports func traits/op)
    ├── dod/                     # table.zig, pool.zig, intern.zig (local + global `sym()`), root.zig
    ├── sync/                    # go.zig, chan.zig, select.zig, promise.zig, root.zig
    ├── coro/                    # generator.zig, scheduler.zig, sync.zig (`AsyncQueue`, `Oneshot`), root.zig
    ├── errors/root.zig          # Thread-local ErrorFrame stack (`fail`, `wrap`, `lastError`)
    ├── time/root.zig            # Duration, Instant, Stopwatch, UTC DateTime (ISO-8601/RFC-3339)
    ├── json/                    # jsonc.zig, value.zig (`JsonValue`/`j`), schema.zig (`json_meta`), root.zig
    ├── fs/                      # root.zig (`fs`), path.zig (`path`), proc.zig (`proc`)
    ├── cli/                     # root.zig (comptime CLI parser) + env.zig (`env`)
    └── http/                    # router.zig, client.zig, server.zig, root.zig
```

---

## 3. Modular Build Options

| Option | Values | Default | Notes |
| :--- | :--- | :--- | :--- |
| `-Dcontext` | `ambient`, `explicit` | `ambient` | **Enforced at compile time**: ambient runtime (0 allocator/`Io` args) vs explicit `Allocator`/`std.Io` required everywhere. |
| `-Doom` | `panic`, `error` | `panic` in `ambient`, `error` in `explicit` | In `panic` mode, OOM panics like Go/Kotlin/JS so chains (`s.trim().toUpper()`) need no `try`. |
| `-Dmem` | `gc`, `mimalloc`, `std` | `gc` | Boehm GC (`bdwgc`), `mimalloc`, or pure-Zig `std.heap.smp_allocator`. |
| `-Dgc` | `true`, `false` | `true` | Convenience toggle (`-Dgc=false` selects `mimalloc` unless `-Dmem` is set). |
| `-Dunicode` | `utf8proc`, `zig` | `utf8proc` | Full Unicode normalization/graphemes/casing or pure-Zig fallback. |
| `-Dregex` | `pcre2`, `zig` | `pcre2` | PCRE2 10.47 UTF-8+UCP or pure-Zig linear-time PikeVM fallback. |

---

## 4. Usage Example (Normal Zig Build + Zero Explicit Init)

```zig
// In your build.zig (standard b.addExecutable):
const zhigh_dep = b.dependency("zig_high", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zhigh", zhigh_dep.module("zhigh"));
```

```zig
// In src/main.zig — standard Zig imports, zero runtime.init, full ZLS support:
const std = @import("std");
const spatial = @import("spatial"); // any standalone Zig module
const zhigh = @import("zhigh");

pub fn main() void {
    const clean = zhigh.str("  café e\u{0301}clair  ").trim().normalize(.nfc).toUpper();
    zhigh.println(.{ "clean:", clean });

    const scores = zhigh.listOf(.{ -5, 10, 25, -2, 40 });
    const min_keep: i64 = 5;
    zhigh.println(.{ "sum:", scores.seq()
        .filter(zhigh.bind(.{min_keep}, struct { pub fn _(m: i64, x: i64) bool { return x >= m; } }))
        .map(zhigh.op.mul(2).then(zhigh.op.add(1)))
        .sum() });

    const counter = zhigh.closure(.{0}, struct { pub fn _(n: *i64) i64 { n.* += 1; return n.*; } });
    zhigh.println(.{ "ticks:", counter.call(), counter.call() });

    var bodies: zhigh.Table(struct { id: zhigh.Symbol, x: f32, y: f32, vx: f32, vy: f32 }) = .{};
    _ = bodies.insert(.{ .id = zhigh.sym("drone.alpha"), .x = 1, .y = 2, .vx = 1.5, .vy = 0.5 });

    // Zero-copy SoA slice handoff into any standard Zig library:
    spatial.integrateSimd(bodies.column(.x), bodies.column(.y), bodies.constColumn(.vx), bodies.constColumn(.vy), 2.0);
    zhigh.println(.{ "moved:", bodies.get(0) });
}
```

---

## 5. Development & Verification Commands

```bash
# Run all test suites (gc+panic, explicit+error+leakcheck, mimalloc, pure-zig zero-C, spatial, ergonomics)
zig build test --summary all

# Override -Doom in ambient mode
zig build test -Dcontext=ambient -Doom=error --summary all
zig build test -Dcontext=ambient -Doom=panic --summary all

# Run examples
zig build run-dod
zig build run-concurrency
zig build run-coro
zig build run-batteries
zig build run-closures
zig build run-interop

# Optional: build & run with the patched Zig 0.17.0+zhigh compiler
./compiler/build_fork.sh
./compiler/out/bin/zig build run-extensions
./compiler/out/bin/zig build run-ext-pipeline
./compiler/out/bin/zig build run-ext-concurrency
./compiler/out/bin/zig build run-ext-web
./compiler/out/bin/zig build run-ext-all
./compiler/out/bin/zig build test --summary all

# Generate HTML + API Markdown docs (`zig-out/docs/`) and run guide doctests
zig build docs --summary all
zig build test-docs --summary all
./compiler/out/bin/zig build test-docs --summary all
```

---

## 6. Optional Compiler Fork (`0.17.0+zhigh`) & Future Extensions

- **`compiler/`** contains a minimal, rebaseable Zig `0.17.0` patch (`compiler/patches/0001-zhigh-extensions.patch`) and `./compiler/build_fork.sh` that links against Homebrew `llvm@22` / `lld@22` without rebuilding LLVM.
- When built with `./compiler/out/bin/zig`, `zhigh.has_compiler_extensions == true` enables zero-boilerplate lambdas with lexical capture (`x => x * scale + 1`, `(a, b) => a + b`, `fn (x) { return x + 1; }`, `req => { const o = try req.json(T); return req.jsonResp(.ok, o); }`), automatic block return-type and inferred error-set deduction, automatic GC-heap promotion for captured `var` bindings across escaping closures, a unified single-hop container coercion & equality protocol (`__zhigh_can_coerce` / `__zhigh_can_eql`) powering implicit coercion to `zhigh.Fn(Sig)`, `*const fn (...)`, `zhigh.String`, `zhigh.Symbol` (`.tag` and `"..."` literals), and custom user types, direct & struct-field functor calls (`f(x)`, `acct.deposit(50)`), null-safe `?.` optional chaining, and value-semantic `==` / `!=` on `String`, `Symbol`, slices, optionals, collections, arrays, tagged unions, and plain structs. Stock Zig `0.17.0` continues to compile and pass all tests cleanly using `zhigh.closure`, `zhigh.bind`, `zhigh.lam`, `zhigh.op`, `s.eql("...")`, and `zhigh.eql(a, b)`:

```zig
// Stock Zig 0.17.0:
const out = xs.seq().filter(zhigh.bind(.{min_k}, struct { pub fn _(m: i64, x: i64) bool { return x >= m; } })).toList();
const email = if (user) |u| (if (u.profile) |p| p.email else null) else null;

// Patched Zig 0.17.0+zhigh:
const out = xs.seq().filter(x => x >= min_k).toList();
const cb: zhigh.Fn(fn (i64) i64) = x => x * scale + 1;
const email = user?.profile?.email;
```

- Optional C **`llhttp`** high-throughput parser backend (`-Dhttp_parser=llhttp`) alongside the default pure-Zig `std.http` backend.
