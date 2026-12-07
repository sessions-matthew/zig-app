# zig-app

A dedicated Zig 0.17 application library extracted from `../editor` on 2026-11-30.
It owns the graphics, platform, and UI sources; it does not import the editor
application, workbench state, or editor build script.

The module graph is `graphics -> skia -> platform -> ui -> zig_app`, with `zig-high`
providing strings, collections, data-oriented tables and pools, closures,
combinators, coroutines, JSON, and other high-level facilities through
`app.high`. Stock Zig works; zig-high's optional compiler fork can provide its
additional language syntax.

## Dual-Backend Rendering (`.skia` / `.native` / `.hybrid`)

`zig_app` supports three rendering modes over the same two-phase `ui.Context` API,
with shared `UxMetrics` and `Theme` tokens keeping widget geometry and UX consistent
across backends:

- `.skia` (default): custom GPU/raster Skia rendering for all widgets and containers.
- `.native`: platform-native controls (`NSButton`, `NSTextField`, `NSSlider`, `NSView` on macOS)
  reconciled by the host without creating a Metal/Skia GPU surface.
- `.hybrid`: Skia surfaces and custom canvases combined with native interactive controls.

Select a mode at launch (`./zig-out/bin/zig-app --backend=native` or `ZIG_APP_BACKEND=hybrid`),
per-app (`app.App(Model, .{ .backend = .hybrid })`), or per-subtree (`var g = ctx.withBackend(.native); defer g.end();`).
Headless offscreen PNG export remains available for any mode via `App.renderPng` / `ui.renderToPng`
(automatic raster `Painter` fallback) and on live macOS windows via `--screenshot=out.png`.

## Build

```sh
zig build test         # framework, lifecycle, header ABI, and raster integration
zig build headers      # run the actual zig-testing translate-c fork
zig build              # translated headers, counter plugin, and macOS host
zig build run          # launch the counter; rebuild to hot reload
zig build test -Dcontext=explicit
# Independent consumer package (uses the same local package cache):
(cd tests/consumer && ZIG_LOCAL_PKG_DIR="$PWD/../../zig-pkg" zig build)
```

The default suite skips inherited tests needing local sockets, interactive Vim,
hardware media fixtures, or the editor's bundled Zig/compiler and Git workspace.
`zig build test -Dsystem-tests=true` enables those environment-dependent tests;
that suite requires the original fixtures and host capabilities. Embedded
Toybox tests remain skipped because that runtime is not linked.

The initial supported build is native macOS. Other platform implementations are
retained from the editor, but their SDK/linker setup is not yet packaged here.
Dependencies use sibling checkout paths to `../zig-high` and
`../zig-testing/vendor/translate-c`. The SkiaSharp runtime defaults to
`../editor/vendor/skiasharp/lib`; set `-Dskia-lib-dir=/absolute/library/directory`
to supply it independently. Skia headers are vendored in this repository.
No downloads or vendor preparation scripts run from the editor build.

High-level defaults use the standard allocator and pure-Zig Unicode/regex
backends. Set `-Dmem=gc|mimalloc|std`, `-Dunicode=utf8proc|zig`,
`-Dregex=pcre2|zig`, `-Dcontext=ambient|explicit`, and `-Doom=panic|error`.
The selected modes follow zig-high's API signatures. Its build currently
configures its own test backends as well, so even pure-Zig consumers may need
its cached optional C dependency packages available on first configuration.

## Use as a library

```zig
// build.zig.zon dependencies:
// .zig_app = .{ .path = "../zig-app" },
const dep = b.dependency("zig_app", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zig_app", dep.module("zig_app"));
```

The dependency also exports the focused `skia`, `platform`, and `ui` modules.
On macOS, applications linked into the executable can pass
`.static_app = .{ .init = initialize, .tick = tick, .deinit = shutdown }`
to `platform.window_host.run`. These C-calling-convention callbacks use the
existing `PlatformContext`; the host calls them per window and does not load or
reload a plugin. This is useful for GC-managed escaping callbacks whose code
must remain mapped. Keep managed window data reachable from GC-scanned roots;
the host's ordinary heap state pointer alone is not a GC root. Release fonts,
canvases, and other native resources in the deinitialization callback.

An app plugin needs only a plain model and a view:

```zig
const app = @import("zig_app");
const Model = struct {
    count: u32 = 0,
    show_dirty_overlay: bool = false,
};
comptime { app.App(Model, .{ .version = 1 }).exportPlugin(view); }
fn view(model: *Model, ctx: *app.Context) void {
    var column = ctx.column(.{ .preset = .panel_card });
    defer column.end();
    ctx.label(ctx.fmt("Count: {d}", .{model.count}), null);
    if (ctx.btn("Increment", .{})) model.count +%= 1;
}
```

`App` supplies fonts, the per-frame arena, two-phase input/paint execution,
idle repaint suppression, the hot-reload ABI, and JSON model snapshots. Bump
its version when the plugin's memory layout changes. Models must have default
values and remain JSON-serializable. `show_dirty_overlay` is consumed by the
inherited plugin runner. Low-level callers may still use `ui.exportPlugin`
and `ui.runTwoPhaseFrame` directly.

Host-persistent `ctx.useState` values must own their bytes: use
`app.InlineString(N)`, not slices into plugin literals or zig-high heap objects.
Keep `app.String`, closures, and collections within the plugin lifecycle;
release them before unload. `App.text` copies a string into the frame arena
with `String.fromWithAlloc`, independent of context/allocator mode. The text
expires at the next frame reset. Allocating transformations on that String
still follow the chosen zig-high backend and require their usual ownership.

For structuring medium-to-large `zig-app` applications (module layering, the
four-tier state/hot-reload model, `Action` queues, data-oriented keymaps, and
idiomatic `zig-high` patterns), see
[docs/application_architecture.md](docs/application_architecture.md).

## Header parsing

`build.zig` invokes the patched `Translator` from
`../zig-testing/vendor/translate-c` against the real SkiaSharp umbrella header.
That fork resolves its patched Aro dependency through its own manifest.
Generated Zig is cached by the build graph, exported as `app.skia.headers`,
and installed at `zig-out/include/skia.zig` with its helper module imports.
Consumers should use the module graph rather than copying that single file.

The typed facade uses the generated function addresses through `c/abi.zig`.
It checks calling conventions, arity, value representations, and aggregate
field layouts before adapting enum and pointer contracts. C headers remain
the authority for native function declarations. The inherited typed enums
and handles are retained; semantic enum names and pointer constness/nullability
are Zig-side contracts. Raw generated bindings are also directly accessible.
Tests force all 257 typed entry points to be checked and exercise a translated
C call against an actual raster surface.

The terminal uses the operating system PTY shell. Embedded Zsh/Toybox are
editor-specific and are disabled here. Additional inherited platform services
remain available as focused modules and are loaded only when used.

## Tracking

Use `../zig-vcs/zig-out/bin/zig_vcs` for status, diff, commit, log, and fsck.
The repository database is `.vcs/db.vcs`; build outputs and package caches are
excluded by `.vcsignore`. The initial extraction preserves the editor's MIT
license. SkiaSharp headers retain their upstream notices.
