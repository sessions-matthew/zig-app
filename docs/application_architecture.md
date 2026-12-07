# Scalable Application Architecture with `zig-app` & `zig-high`

This guide defines how to organize medium-to-large native applications built on `zig-app` (`BackendMode.native` / `.hybrid` / `.skia`) and `zig-high` (`app.high` + `0.17.0+zhigh`), distilled from real scaling and hot-reload lessons in `zig-lightning`.

---

## 1. Core Design Principles & Module DAG

Large UI apps fail when domain logic, transient view formatting, persistent snapshot state, and action dispatch collapse into a single "god struct" file (for example, a 1,700+ line `model.zig` imported by every view). Enforce a strict, acyclic dependency direction inside every application:

```text
state/snapshot  -->  features/*  -->  actions/*  -->  views/*  -->  plugin.zig / main.zig
   (Tier 1)           (Tier 3)         (Reducer)       (Tier 4)       (ABI & Host Entry)
```

- **`features/*` (domain logic, parsers, indexes, pollers) must NEVER import `app.Context` (`ui.Context`) or `views/*`.** Every feature stays 100% testable in headless `zig test` without creating windows or mock UI passes.
- **`views/*` (stateless two-phase presenters) must NEVER mutate cross-feature runtime internals directly.** Views read `Model` + read-only projections of `Runtime`, build per-frame view lists in `uic.arena`, and append typed `Action` values during `Pass.input`.
- **Keep files single-purpose (~250–600 lines max).** Split persistent snapshot definitions (`state/snapshot.zig`), runtime orchestration (`state/runtime.zig`), reload handoff (`state/reload.zig`), domain services (`features/<domain>/`), command dispatch (`actions/`), and UI panes (`views/`) from day one.

---

## 2. Recommended Directory Layout

```text
my-app/
├── build.zig                      # High.bootstrapWithArgs + fast plugin/host/preview/test targets
├── build.zig.zon
└── src/
    ├── main.zig                   # Native host entry (`high.cli.parseSlice` + `window_host.run`)
    ├── plugin.zig                 # Hot-reload ABI exports (`on_init`, `on_reload`, `on_tick`, `on_deinit`)
    ├── state/
    │   ├── snapshot.zig           # Tier 1: Serializable `Model` (POD + `InlineString`)
    │   ├── runtime.zig            # Tier 3: Plugin-owned domain services & `zig-high` containers
    │   └── reload.zig             # Tier 2: `onBeforeReload` / `onReload` `StateStore` adapters
    ├── actions/
    │   ├── action.zig             # Tagged `Action` union + `ActionQueue` (`high.List(Action)`)
    │   ├── keymap.zig             # Data-oriented `Keybinding` table (`mods`, `key`, `when`, `command`)
    │   └── dispatch.zig           # Deterministic post-input reducer (drains queue between frames)
    ├── features/
    │   ├── workspace/             # Tree scanner (`Table`/`List`), search index, buffer `Pool`
    │   ├── vcs/                   # `SubprocessPoller`, diff/log parsers, `Map` status index
    │   └── tasks/                 # Async runner + `Regex` diagnostic extractor
    └── views/
        ├── workbench.zig          # Root frame layout (`Pass.input` + `Pass.paint`) + `Action` flush
        ├── sidebar.zig            # Pure presenter reading indexed workspace/VCS views
        ├── pane.zig               # Split leaf presenter (`editor` / `preview` / `terminal` / `graph`)
        └── overlays.zig           # Scoped `uic.arena` command palette, prompts, & context menu
```

---

## 3. The Four-Tier State & Ownership Model (Hot-Reload & `dlclose` Safety)

`zig-app` separates state into four explicit lifetimes so `.dylib` hot-reloading never leaks memory or leaves dangling host pointers after `dlclose`:

| Tier | Where It Lives | Allowed Types | Reload Survival | Rule / Gotcha |
| :--- | :--- | :--- | :--- | :--- |
| **1. `Model` (`doc`)** | Host JSON `SnapshotBuffer` (`state/snapshot.zig`) | POD structs, enums, fixed arrays, `app.InlineString(N)` | Survives layout changes via JSON | **No `high.String` or slice pointers.** Bump `App` `.version` if incompatible. |
| **2. `StateStore`** | Host memory via `uic.useState` (`state/reload.zig`) | Self-owned values (`u8`, `bool`, `InlineString`, `VTerm`, `c_allocator` stashes) | Survives when `(key, @sizeOf(T), hash)` matches | Store irreplaceable OS/PTY handles (`VTerm`) under **primitive keys** (`has_bterm_0`, `term_0`), not big composite stash structs whose `@sizeOf` changes! |
| **3. `Runtime` (`rt`)** | Owning plugin heap (`state/runtime.zig`) | `high.List`, `Pool`/`Handle`, `Table`, `Map`, `Regex`, `StringBuilder`, `SubprocessPoller` | Rebuilt from Tiers 1–2 on reload; freed in `deinit` | Keep all allocations & callbacks plugin-owned; avoid lazy `atexit` (`high.runtime.defaultIo()`). |
| **4. Frame (`uic.arena`)** | Reset every frame (`views/*`) | Filtered/sorted UI slices, formatted display labels (`App.text`) | Ephemeral (single frame) | Scope pipelines via `high.runtime.withAllocator(uic.arena)` — zero `deinit()` needed. |

**Critical Hot-Reload Invariant**: On `.dylib` reload (`app_on_reload`), initialize host UI/runtime state **without** calling `app_init` before `loadSnapshotJson` — otherwise `app_init` overwrites `ctx.snapshot_buffer` with a fresh default `Model{}` and silently discards live terminals, split layouts, and workspace state. Notice also that `app.App` and manual `AppState` wrappers must free Tier 3 containers deterministically in `deinit()`.

---

## 4. Unidirectional `Action` Queue & Data-Oriented Keymaps

Never store pending user intent as a single scalar slot (`rt.pending: PendingAction = .none`): if a toolbar click, focus change, and menu item fire during the same input pass, later writes silently overwrite earlier ones. Instead, accumulate into a bounded queue and reduce once after `Pass.input`:

```zig
pub const ActionQueue = struct {
    items: high.List(Action) = .{},

    pub fn push(self: *ActionQueue, action: Action) void {
        if (self.items.len() < 64) self.items.append(action);
    }

    pub fn drain(self: *ActionQueue, model: *Model, rt: *Runtime) void {
        var guard: usize = 0;
        while (self.items.len() > 0 and guard < 16) : (guard += 1) {
            var batch = self.items.seq().toList(); // snapshot current wave; follow-ups append safely
            defer batch.deinit();
            self.items.clear();
            for (batch.constItems()) |act| applyAction(model, rt, act, self);
        }
    }
};
```

Pair this with a **data-oriented `Keybinding` table** shared between global shortcut polling, context menu labels, and the Command Palette so shortcut hints and dispatch never drift:

```zig
pub const WhenMask = packed struct(u8) {
    no_modal: bool = true,
    not_terminal: bool = false,
    editable_buf: bool = false,
    _pad: u5 = 0,
};

pub const Keybinding = struct {
    cmd: bool = false,
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    key: app.ui.Key,
    when: WhenMask = .{},
    command: CommandId,
};
```

---

## 5. Two-Phase UI Determinism (`Pass.input` vs `Pass.paint`)

`ui.runTwoPhaseFrame` executes two deterministic passes over your `view` function:

1. **`Pass.input` (CPU-only)**: Hit-testing, keyboard/mouse handling, native control event consumption, and enqueuing `Action`s. No pixel drawing.
2. **`Pass.paint` (damage-clipped)**: Draws changed regions (`.skia`/`.hybrid`) or reconciles platform `NSView` trees (`.native`).

**Rules for bug-free scaling:**
- **Same tree shape in both passes.** Never mutate list lengths, split counts, or visibility flags mid-`view` during `Pass.input` if `Pass.paint` will see a different widget tree in the same frame; push an `Action` and apply mutations cleanly via `ActionQueue.drain()` right after `Pass.input` (or between ticks), requesting another frame when `changed == true`.
- **Scope every repeating item.** Wrap repeated panes, sidebar rows, and menu entries in `uic.pushScope(idx)` / `defer uic.popScope()` (or unique `label##id` suffixes) so `StateStore` and native view recycling match reliably.
- **Preserve idle repaint suppression.** Poll background `SubprocessPoller`s and `VTerm` PTYs in `Pass.input` and only mark dirty / request redraws when output bytes or cursor/focus states actually change.

---

## 6. Idiomatic `zig-high` & `0.17.0+zhigh` Construct Guide

Prefer `zig-high` DOD containers and `0.17.0+zhigh` syntax extensions over ad-hoc C-style structs, manual buffer triples (`ptr + len + cap`), and nested loops:

| Application Need | Legacy / Ad-Hoc Pattern | Idiomatic `zig-high` + `0.17.0+zhigh` | Why It Scales Better |
| :--- | :--- | :--- | :--- |
| **Open buffers, panes, dialogs** | Fixed `[32]Slot` + manual `u16` indices | `high.Pool(Buffer)` + `high.Handle(Buffer)` | Pointer-free 64-bit generation check prevents stale-index bugs after close/reopen. |
| **Files, symbols, diagnostics** | `[]Item` structs + linear `for` counters | `high.Table(Row)` (SoA) + `.countWhere(r => !r.is_warn)` | Cache-linear columns (`table.constColumn(.line)`), zero-copy slices. |
| **Per-frame badges (Explorer VCS)** | Scanning `vcs.changes` per visible file (`O(N*M)`) | Rebuild `vcs.index = changes.associateBy(ch => ch.path.slice())` on refresh | `O(1)` lookup per row: `vcs.statusFor(rp)?.status` in Explorer paint/input. |
| **Text / diff / log buffers** | `?[]u8` + `len` + `cap` + manual `realloc` | `high.StringBuilder` or `high.List(u8)` | Eliminates duplicated `ensureStorageCap` helpers across `buffers`, `diffs`, `waves`. |
| **Rolling output log** | Fixed array + `while (i < N) arr[i] = arr[i+1]` shift | Ring index over fixed buffer, or `high.List(OutputLine)` | Avoids `O(N)` memory copies on high-volume task output. |
| **Line & diagnostic parsing** | Manual `indexOf(":")`, slicing, trim loops | `high.fs.lines(out).seq()` + `high.mustRe("^(?<path>.+?):(?<line>\\d+):(?<col>\\d+): (?<kind>error|warning): (?<msg>.+)$")` | Named capture groups + handles Windows CRLF & edge cases concisely. |
| **Command palette / filters** | Fixed `[128]T` stack arrays + manual insertion sort | `const sc = high.runtime.withAllocator(uic.arena); defer sc.deinit();` + `List` + `.sortWith((a, b) => a.score > b.score)` + `.map(c => c.item)` | Unbounded within the frame arena with zero manual `deinit()`. |
| **Host CLI parsing** | Manual `while (i < args.len)` string-prefix `if/else` | `high.cli.parseSlice(HostOpts, args)` + `high.cli.helpText` | Single source of truth for flags, short aliases, defaults, and `--help`. |
| **String/optional comparisons** | `std.mem.eql(u8, a, b)` + nested `if (opt) \|v\|` | Slice `a == "zig"`, `opt?.field` (`?.`), `items.find(x => x.id == id)?.line` | Cuts boilerplate in half while remaining strict and explicit. |

> Note: Remember `0.17.0+zhigh`'s `?.` operator chains **struct/optional fields** (`user?.profile?.email`), not method calls (`map.get(k)?.field` works; chaining a method after `?.` is intentionally unsupported).

---

## 7. Async Work & Plugin vs `.static_app` Execution

- **Never block the UI thread.** Avoid synchronous `fork`/`waitpid` shells (`runShellCapture`) on UI ticks; route long-running VCS refreshes, workspace scans, and build tasks through non-blocking `app.platform.SubprocessPoller` or `AsyncTask` instances polled in `Pass.input`.
- **Choose the right host linkage for your concurrency needs:**
  - **Hot-Reload `.dylib` Plugin (fast iteration):** Use `-Dmem=std` or `withAllocator` inside UI passes. Do **not** spawn `high.go` / `WaitGroup` worker threads or trigger `high.runtime.defaultIo()` inside the `.dylib`, because `std.Io.Threaded` registers C `atexit` handlers whose function pointers become invalid if the plugin is `dlclose`d.
  - **Static Native App (`window_host.run(.{ .static_app = ... })`):** Compiled directly into the executable, so code stays mapped for process lifetime. Here Boehm GC (`-Dmem=gc`), `high.go`, `WaitGroup`, `Chan`, and escaping GC closures are completely safe (keep managed roots reachable from GC-scanned globals rather than opaque host heap pointers).

---

## 8. Fast Build & Hot-Reload `build.zig` Recipe

1. **Share `zig-high`'s cached toolchain bootstrap:** Call `High.bootstrapWithArgs(b, target, optimize, .{ "install", "run", "test", "preview", "plugin", "fmt" }, &.{ ... })` instead of duplicating `ensure_compiler.zig` (`~0.14s` cached no-op).
2. **Gate heavy backends for native macOS builds:** Forward `-Dskia=false -Dwasm-support=false` to `zig_app` on pure-native targets (`~3.7s` cold build, `~0.4s–1s` incremental `.dylib` reload). Keep an optional Skia-enabled `preview` step for headless PNG rendering.
3. **Strip only the fast-reload plugin by default:** Set `.strip = if (optimize == .debug) !debug_symbols else null` on the `.dylib` (`~4.8 MB`, `~850` symbols), while leaving DWARF enabled on `host` and `test` binaries so test failure stack traces stay readable.

---

## 9. Case Study: High-Leverage Refactoring Targets in `zig-lightning`

Even after migrating key loops in `zig-lightning` to `high.List`, `high.seq`, `=>`, `?.`, and `==`, several architectural cleanups remain high-ROI examples of this guide in practice:

| Area in `zig-lightning` | Current State | Recommended Architecture Improvement |
| :--- | :--- | :--- |
| **`src/model.zig` (`1,778` lines)** | Mixes snapshot `Model`, `WorkbenchRuntime`, `PendingAction`, buffer I/O, split tree ops, and jump history in one file. | Split into `state/snapshot.zig`, `state/runtime.zig`, `actions/action.zig`, and `features/buffers.zig`. |
| **`rt.pending: PendingAction`** | Single-slot enum cleared per tick; concurrent UI + shortcut triggers in one pass can collide. | Replace with `actions: high.List(PendingAction)` drained cleanly after `Pass.input`. |
| **Repeated `?[]u8 + cap + len` buffers** | Hand-rolled in `OpenBuffer`, `TaskRunner`, `diff_old_buf`, `diff_new_buf`, and `wave_buf`. | Consolidate onto `high.StringBuilder` (or `high.List(u8)`) + `high.Pool(OpenBuffer)` / `Handle`. |
| **`vcs.statusForPath` per Explorer row** | Linear `.find(...)` over `vcs.changes` for each visible tree node on every frame. | Cache a path-keyed `high.Map` index alongside `VcsState.changes` on refresh for `O(1)` lookup. |
| **Sync `vcs.runShellCapture`** | Blocks UI thread during `zig_vcs`/`git` refresh & diff/log commands. | Move behind `SubprocessPoller` / `AsyncTask` drained non-blockingly in `Pass.input`. |
| **Manual diagnostic & CLI parsing** | Index-slicing `parseDiagnosticLine` in `tasks.zig` and manual prefix loop in `main.zig`. | Replace with `high.Regex` named groups + `high.cli.parseSlice`. |
| **Imperative shortcut `if`-chain** | Long sequential `if (kev.cmd and ...)` chain in `commands.zig`. | Table-driven `[]const Keybinding` searched with `WhenMask` context predicates. |

### Four-Layer Verification Checklist

Before committing structural changes in any `zig-app` application:
1. **Domain unit tests (`features/*`)**: Run headless parsers, `Pool`/`Table`/`Map` invariants, and reducer `Action` transitions (`zig build test`).
2. **Two-phase UI determinism tests**: Simulate `Pass.input` + `Pass.paint` frames via `ui.runTwoPhaseFrame` and assert idle frames return `dirty == false`.
3. **Hot-reload survival tests**: Exercise `onBeforeReload` -> `onReload` snapshot round-trips (dirty buffers, active panes, live terminal handles, selection state).
4. **Native visual & VCS integrity checks**: Capture `--backend=native --screenshot=...` / `zig build preview`, inspect rendered output, and run `../zig-vcs/zig-out/bin/zig_vcs fsck` (`test ! -e .git`).
