# zig-app contributor guide

Use Zig 0.17 and `../zig-vcs/zig-out/bin/zig_vcs`; do not initialize Git.
Run `zig build test`, `zig build`, and `zig_vcs fsck` before committing.

Maintain the dependency DAG: graphics -> platform -> UI -> application facade.
Keep application domain state out of the reusable framework. Native macOS is
the currently verified build; do not claim SDK/port coverage without testing.

Preserve two-phase input/paint layout determinism, CPU-only input passes,
damage-clipped drawing, idle repaint suppression, scoped widget IDs, cached
text rendering, and frame-arena ownership. Add two-phase tests for UI changes.

Host StateStore values must own their data and remain safe after dlclose.
Use InlineString for persistent text. Keep zig-high allocations, closures,
and worker lifetimes within the owning plugin; register GC worker threads
through zig-high's runtime when selecting the GC backend. See
`docs/application_architecture.md` when structuring consumer applications.

Use the zig-testing translate-c dependency for C headers. Native Skia symbol
bindings must pass the c/abi.zig checks; do not add handwritten extern functions
that bypass parsed declarations. Preserve upstream copyright notices.
