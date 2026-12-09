# `-dev` closure leak — investigation notes (2026-12-03)

Status: investigation complete, fix **deferred** to a future task. The goal of that
task: drop the `-dev` store paths out of the Docker image at the **layering stage**.

## Problem

The runtime closure of pcsx2 2.8.2 (and therefore the whole image) carries **79 `-dev`
store paths**; 75 of them (66.5 MB raw) are pcsx2-exclusive: `qtbase-dev`, `qttools-dev`,
`qtdeclarative-dev`, `qtwayland-dev`, `qtsvg-dev`, `kddockwidgets-dev`, `vulkan-loader-dev`,
`ffmpeg-dev`, `vulkan-headers`, etc. They have no runtime value — pure compile-time
metadata leaking into the image.

## Verified facts

1. **No runtime reference exists.** All ~2,900 ELFs in the closure were scanned with
   `readelf -d`: **zero** have RUNPATH/RPATH entries pointing into `-dev` paths. Every
   RUNPATH points at a `-lib`/`out` output (e.g. `qtbase-6.12.0/lib`). The binaries link
   the real `.so` files; the dev outputs are dead weight.
2. **Mechanism**: current nixpkgs stdenv writes `nix-support/propagated-build-inputs`
   during fixupPhase (`recordPropagatedDependencies`, `pkgs/stdenv/generic/setup.sh`);
   `_multioutPropagateDev`
   (`pkgs/build-support/setup-hooks/multiple-outputs.sh:150–235`) appends the `dev`
   output of each multi-output dependency (e.g. KDDockWidgets propagates
   `qtbase-dev + qtdeclarative-dev`). Nix's DB text-scan treats those strings as runtime
   references, so the DB closure — what `nix-store -qR` and `dockerTools` consume —
   includes them.
3. This is why `strictDeps = true` didn't prevent it: the dev paths are not pcsx2's
   build inputs, they are *propagated* references recorded at build time.
4. nixpkgs already solves the "CMake links against dev symlinks" problem for us: the ld
   wrapper's `resolveLibDir` (`pkgs/build-support/wrapper-common/utils.bash`) rewrites
   dev lib dirs to the real lib output at link time. PCSX2's CMakeLists set no
   RPATH/RUNPATH; the Nix ld wrapper does. So nothing needs relinking — only filtering.

## Fix levers (future task)

The filter must happen at image layering, not build time:

- **dockerTools** (current tool): `streamLayeredImage` accepts `layeringPipeline`,
  which swaps auto-layering for `dockerMakeLayers` (flatten-references-graph). Its
  `remove_paths (paths, graph)` op (lib.py:312) drops explicit store paths.
  - **Wrinkle**: the pipeline is an eval-time literal, so the store-path hash list must
    be produced *at build time* (a probe derivation enumerates the built closure and
    emits the pipeline JSON) — floating nixpkgs means hashes are unknown at eval time.
  - Failure mode is safe: a listed path missing from the closure → graph unchanged
    (no shrink, no error).
- **nix2container** (comparison): computes the closure identically
  (`exportReferencesGraph.graph` in `default.nix`) → **same leak**. Open upstream issue
  #213 is the same `propagated-build-inputs` mechanism. Its `buildLayer`/`layers`/`ignore`
  give explicit composition but no pattern filter either. Its other advantages (archive-
  less store usage, incremental push skipping already-pushed layers, pinned explicit
  layers, OCI-native push/serve) matter for the iteration workflow, not for the dev leak.

**Recommended order**: decide the image tool first (dockerTools vs nix2container), then
add the `-dev` filter at that tool's layering stage.

## Numbers

| | |
|---|---|
| v12 compressed tar | 1,002,405,982 B |
| closure paths | 457 (dropwrap) / 459 (v12 baseline) |
| `-dev` paths in closure | 79 total; 75 pcsx2-exclusive = 66.5 MB raw |
| pcsx2-exclusive total | 145 paths / 352 MB raw (dev is ~19% of it) |

## Method (to reproduce)

```bash
# closure
nix-store -qR <storepath> > clo.txt          # 457–459 paths; grep -- '-dev'
# ELF scan: magic-filter ELF candidates, then
readelf -d <elf>                              # NEEDED + RUNPATH/RPATH per ELF
# map every RUNPATH dir to its closure owner → 0 point into *-dev paths
```
