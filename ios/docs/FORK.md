# MapLibre Native fork — provenance

`ios/Vendor/MapLibre.xcframework` is **not** the upstream SPM package. `project.yml` comments out
`maplibre-gl-native-distribution` and links a locally-built xcframework instead, and `ios/.gitignore` ignores
`Vendor/*` — so the repo otherwise records **no version of its own map renderer**. `useMapLibreMap` defaults
**true**, so this binary is the shipping map engine, not a dev-only artifact. This file is that missing record.

## Backed up at

The shipping engine's source is branch `globe/zoom-blend-hit-test`, commit as below. It is backed up as the bundle
`ios/Vendor-src/globe-fork-delta.bundle` in this repo (how to restore it: the README beside it).

**Private GitHub repo `git@github.com:lawgorithims/maplibre-native.git`, branch `globe/main`** holds the fork's history up to
the engine of build 121. The commits after that have not been pushed there. Once they are part of `globe/main`,
`ios/Tools/sync_fork.sh` can be used again; until then it stops by itself.

## Pinned state (update on every engine build)

| | |
|---|---|
| Fork repo (local) | `~/CommSight/maplibre-zoomfix` |
| Fork remote (backup) | `git@github.com:lawgorithims/maplibre-native.git` (private) |
| Fork branch | `globe/zoom-blend-hit-test` (a straight continuation of `globe/main`; not pushed to the backup yet) |
| Fork commit | `8eca32e3cca8` |
| Upstream base | `4ec05558c849954b551c55300b31a48616d4da35` (maplibre/maplibre-native) |
| Delta vs upstream | 62 commits, 111 files |
| Recorded | 2026-12-30, first in app build 122 (builds up to 121: `c4f21a7b669a`) |

## ⚠️ Release-integrity risks (open)

1. **The xcframework is untracked** (~48 MB, `Vendor/*` gitignored). A clean clone must rebuild the renderer
   from the backup repo (above); there is no App-Store-build-number → fork-commit mapping yet — record the fork
   commit in the release notes / What-to-Test for each build.
2. **Most of the fork delta is unreviewed.** 90+ files differ from upstream — including `subdivision.cpp`,
   `collision_index.cpp`, `placement.cpp`, `render_orchestrator.cpp` and the Metal shaders — all in the binary
   every pilot runs. Only the tile-cover / transform-state / raster-layer slice has been audited.
3. ~~**dSYM**: the archive did not include the MapLibre.framework dSYM~~ — **CLOSED (build 85)**.
   `sync_fork.sh` now stages the device dSYM at `ios/Vendor/MapLibre.framework.dSYM` and
   `ship_testflight.sh` folds it into `<archive>/dSYMs/` after a **UUID match check** (mismatch warns and
   ships without, rather than mis-symbolicating). `Vendor/*` is gitignored, so the dSYM is local-only and
   must be re-staged (`sync_fork.sh`) on any machine that rebuilds the renderer.

## Rebuild

Since build 122 the engine is built with CMake. It needs `cmake`, `ninja` and `ccache`, and the fork with its submodules:
after restoring it (`ios/Vendor-src/README.md`), run `git submodule update --init --recursive` in it once, which does
download. Set `FORK` to where it is; the default is `~/CommSight/maplibre-zoomfix`. From the root of this repo:

```
export APP=$PWD
cd $APP/ios/Tools/map-engine && tar xzf gen/out.tar.gz -C gen      # style sources that a Bazel target would generate
./cfg.sh /tmp/engine-dev iphoneos        && ninja -C /tmp/engine-dev ios-sdk-static
./cfg.sh /tmp/engine-sim iphonesimulator && ninja -C /tmp/engine-sim ios-sdk-static
./framework.sh /tmp/engine-dev iphoneos        <old ios-arm64/MapLibre.framework>     /tmp/out-dev
./framework.sh /tmp/engine-sim iphonesimulator <old simulator/MapLibre.framework>     /tmp/out-sim
xcodebuild -create-xcframework -framework /tmp/out-dev/MapLibre.framework -framework /tmp/out-sim/MapLibre.framework \
  -output $APP/ios/Vendor/MapLibre.xcframework          # move the old one away first
```

`framework.sh` takes headers, strings and pictures from an older framework of this fork. With none at hand, the one in
MapLibre's own iOS release (maplibre-gl-native-distribution, 6.27.0) has the same files, but not the globe switch in its
headers: take those from the fork's `platform/ios` and `platform/darwin`. This last way has not been tried. Copy `/tmp/out-dev/MapLibre.framework.dSYM` to
`ios/Vendor` as well, put both UUIDs into `ios/Tools/map-engine.txt`, and make the bundle in `ios/Vendor-src` again. The ship
script refuses any other engine. The simulator part is Apple silicon only.

The Bazel build, used up to build 121:

```
cd ~/CommSight/maplibre-native
bazelisk build //platform/ios:MapLibre.dynamic --//:renderer=metal --compilation_mode=opt \
  --copt=-g --copt=-Oz --strip=never --output_groups=+dsyms --apple_generate_dsym
unzip bazel-bin/platform/ios/MapLibre.dynamic.xcframework.zip -d <app>/ios/Vendor/
```
