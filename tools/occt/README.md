# OCCT build and relinking

Open CASCADE Technology (OCCT) is a shipped dependency. Swiftium's bridge uses public OCCT APIs; no OCCT implementation is
translated into Swift. `.refs/` remains off limits.

OCCT 7.9.2 is pinned by SHA-256 in `tools/build_occt.py`. Its unmodified official
source archive is https://github.com/Open-Cascade-SAS/OCCT/archive/refs/tags/V7_9_2.tar.gz.
The script downloads a pinned CMake 3.31.8 distribution locally, verifies both
archives, and builds the STEP reader, mesher and required transitive toolkits.
No system installation is performed. Viewers, DRAW, OpenGL and optional external
libraries are disabled. Some visualization support toolkits are transitive
requirements of OCCT's STEP toolkit; they do not create a viewer.

Run from the repository root on an Apple silicon Mac with Xcode and Python 3.12 or newer installed. A clean build into an empty cache
(Python 3.15.2, Xcode 27.2 27B52, about 50 minutes on a 10-core Mac) gave the same three slices as the
vendored copy: same members, platforms, minimum OS versions and headers, and no build paths in the archives:

```sh
python3 tools/build_occt.py
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --package-path SwiftiumKit
```

The script uses `DEVELOPER_DIR` when it is set, else `/Applications/Xcode.app/Contents/Developer` (so it works when
`xcode-select` points at the Command Line Tools); set it for an Xcode installed elsewhere.

The first command builds Release arm64 slices for macOS 15, iOS 18 and the iOS
simulator into the ignored `SwiftiumKit/Vendor/SwiftiumOCCT.xcframework`. It uses at most four
compiler jobs. `--platform macos` builds only the desktop slice; later calls for
`ios` and `simulator` keep the slices already built in the same cache. Without
this artifact `Package.swift` stops with a message naming this script (OCCT is required). Default downloads and build
files live under `.build/occt`; `--cache /absolute/path` selects another directory, and `--output /absolute/path/SwiftiumOCCT.xcframework`
writes the XCFramework elsewhere (for a trial build that leaves the vendored copy alone). In a worktree whose
`SwiftiumKit/Vendor/SwiftiumOCCT.xcframework` is a link to the main checkout, the script replaces the link, never its target.
The dependency is linked statically, including the bridge; dead stripping is
available in the final application link.

To modify/relink OCCT: retain the verified original archive, edit its extracted
source under the chosen cache directory, remove affected CMake build outputs if
needed, and rerun the script. It reuses the extracted source, compiles changes,
and replaces the XCFramework. Rebuild Swiftium from the complete corresponding
source, using the same command or the Swiftium Xcode scheme. To replace the
library independently, preserve the public `SwiftiumOCCT.h` C ABI and its module
map and replace the XCFramework with equivalent platform slices. Xcode signing
for a user's own iPhone requires their own account/provisioning, without changing
Swiftium's bundle identifier in the shared project.

The LGPL 2.1 text and OCCT exception are beside this file and copied into the
app's visible Licences sheet. Before public binary distribution, publish the
complete corresponding Swiftium and OCCT source/build materials for that binary
(including any dependency modifications), the toolchain versions and build
instructions, and retain the notices. This repository does not yet designate a
public release source host; a build is not a completed distribution compliance
review. Nothing here restricts modification/relinking rights granted by LGPL.

Meshing uses a 0.025 mm chord tolerance and 0.35-radian angular tolerance. The
native bridge serializes kernel access, resolves STEP units/assembly locations,
returns indexed positions and normals, catches OCCT/C++ errors and cooperates
with cancellation during transfer/meshing. Input is limited to 16 MiB; default
output is one million triangles per asset and 128 MiB of cached unique meshes
per document. These bound returned geometry, not OCCT's temporary allocations.
Initial STEP parsing has no OCCT progress callback and completes before it can
observe cancellation. XCAF transfers surface RGBA styles for solids, faces and
located assembly occurrences. Unstyled faces use the saved Altium body colour;
`BODYOVERRIDECOLOR` explicitly selects that colour for every face. Body opacity
multiplies imported surface alpha in the Metal 3D view. CPU diagnostic projections show
surface RGB but approximate transparency as opaque, with a scene diagnostic.
Textures, layer-assigned styles, visibility and lighting-material properties
remain outside this preview. Embedded external-file references are rejected
before transfer, rather than opening filenames from the payload.
Placement follows documented body
origins and rotations; comparison against aligned Altium 3D references remains
required for complex compound rotations and bottom-side conventions.

## Board STEP writing

`swiftium_occt_write_board_step` builds one XCAF assembly in millimetres and writes it with
`STEPCAFControl_Writer` (AP214, colours and names) to memory (`swiftium_occt_free` releases it): the board
prism (`BRepBuilderAPI_MakePolygon`/`MakeFace` + `BRepPrimAPI_MakePrism`) minus its inner rings and every hole
(cylinder, or a stadium for a slot) in one `BRepAlgoAPI_Cut` (tools overshoot 1 mm so no face is coplanar), then
per part either its model's free shapes, each model read once into the same document with `STEPCAFControl_Reader`
(external references refused, a failed read leaves nothing behind) and added as a component at the part's
`gp_Trsf`, or its envelope prism with the body colour. `swiftium_occt_step_part_boxes` re-reads a file and
returns the exact boxes (`BRepBndLib::AddOptimal`) of each free assembly's components. Both hold the kernel
mutex. These use toolkits the build already produces (TKPrim, TKBO, TKTopAlgo, TKDESTEP, TKXCAF), so
the CMake configuration is unchanged; changing `Bridge.cpp` only needs the script rerun with an existing
`--cache` (it recompiles the bridge, relinks the three slices and writes the XCFramework to `--output`, never
through a Vendor symlink; about 2 minutes).

## Device checks

After building all slices, `tools/ios-bench.sh <device-id> <team-id>` bundles the
existing private R1/R2 selection in the benchmark target and runs
`benchEmbeddedSTEPRendering` alongside the earlier tests. `STEP_BENCH` JSON
reports source hashes, actual STEP instance/unique geometry counts, scene and
Metal upload times, cold first offscreen frame, warm frame median,
and process memory. The first PNG and JSON are saved in the test application's
temporary directory. Camera changes must produce different rendered images.
Cold/warm here distinguishes initial versus retained GPU frames; there is no
persistent disk model cache. These are real Metal snapshots on the selected
phone, but they do not measure touch gestures or sustained 120 Hz presentation.
