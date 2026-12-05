Read-only review of `main` at `9886269a`, 2026-11-10, by a subagent of the architecture session. Evidence for [the plan](../windows-port-plan.md); line numbers describe that snapshot, not HEAD.

## SUMMARY (under 500 words)

**Recommended seam:** one level above the GPU API. Backend-neutral *scene plan* (retained geometry, chunks, patch slots) and *frame plan* (ordered passes, about ten draw kinds), executed by a small native backend: Metal on Apple (today's calls and shader, moved), Direct3D 11 on Windows. Not a generic "GPU device" protocol; not one renderer per platform.

**Why:** `SwiftiumRender` is 3,212 lines: about 2,000 neutral logic, 545 Metal-touching plus 130 lines of MSL, 550 CoreGraphics/CoreText. The neutral part (grouping, chunk culling, patch by lineage, staged open) is the hard, tested part, but it is typed on `MTLBuffer` inside `MetalPCBRenderer` (1,437 lines). The Metal surface is small: 15 + 4 pipelines, shaders as Swift strings, no compute, no MSAA in 2D, a per-layer R8 mask with MAX blend. All of it exists in D3D11 except the schematic Darken blend, which reads the framebuffer in the shader (`MetalPCBRenderer.swift:1395-1405`). A GPU-device protocol cannot express that and would wrap every Metal call; a plan makes it a draw mode and can be tested without a GPU.

**Verified facts that matter:**
- One canvas (`MetalBoardCanvas`, CAMetalLayer + CAMetalDisplayLink) draws PCB, sheets and libraries from the same `PCBScene`. 3D uses MTKView. Thumbnails, probe tiles, previews and PDF use CoreGraphics.
- Every overlay (selection, edit preview, grid, net labels, guides, DRC markers) is a separate `MetalPCBRenderer` over a small scene (`MetalBoardCanvas.swift:544-579`); an overlay with text allocates a new 2048 x 2048 glyph atlas; screen-sized decorations rebuild on every zoom.
- Dragged objects are hidden by filtering the scene and rebuilding a renderer (`LibraryViewer.swift:340-349`). The PCB viewer has no drag editing yet.
- After a scene patch, unchanged layer groups reuse their buffers; a changed group is copied whole into new buffers and only changed slots rewritten (`patch`, `:186-270`). Fine per commit, not per frame.
- Text outlines and metrics come from CoreText inside `SwiftiumDerived` (`SceneTextLayout.swift`); only PCB stroke text is own code. No TrueType scene can be built on Windows without a text service.
- No own PDF writer: both PDFs use the CG PDF context. The SVG writer is own but fed `CGPath`.
- About 850 of the 1,171 lines of `BoardCanvasView` are platform-neutral but live in the NSView/UIView subclass.

**Required changes:** R1 split `MetalPCBRenderer` into plan + Metal executor (M-L, behaviour-identical, guarded by digest and pixel tests). R2 neutral frame/target API (M). R3 extract a UI-free canvas core, generic over the renderer (M). R4 dynamic overlay batch, shared glyph atlas, screen-space instances (M). R5 hide mask by identity (S-M). R6 text service: CoreText stays on Apple, DirectWrite on Windows (L). R7 vector sink and own PDF sink (M). R8 same split for 3D, drop Apple `simd` types from Derived API (M). R9 opaque raster image instead of `CGImage` (M). R10 the D3D11 backend, HLSL, host and input adapters (L).

**Order:** R1, R2 on Apple first; R4, R5 before any PCB drag editing; R6 before Windows scene work.

**Top risks:** Windows TrueType geometry will differ slightly from the Mac's (owner decision); refactoring the working renderer; Darken emulation; building the editor on the current overlay pattern; 60 Hz at 10^6 primitives is unmeasured (`pcb-large-frame-*` baselines are empty).

Nothing was built or run; all Windows statements are inference.

---

## FULL REPORT

# Renderer, canvases and input path: seam for Windows (goal A) and the PCB editor (goal B)

Read-only analysis of `swiftium` at `main` 9886269a, 2026-11-10. Nothing was built or run.
"Verified" means read in the cited file. "Inference" means my conclusion; nothing on Windows was tested.
Paths are relative to the repo root; `Render/` = `SwiftiumKit/Sources/SwiftiumRender/`, `Derived/` = `SwiftiumKit/Sources/SwiftiumDerived/`, `Editor*/` = `SwiftiumKit/Sources/SwiftiumEditor*/`.

## 1. Render pipeline per surface

### 1.1 Map

| Surface | Draw API | Input | Where tessellation / batching happens | Host |
|---|---|---|---|---|
| PCB 2D canvas | Metal | `PCBScene` | Polygons triangulated in Derived (`SceneMesh` inside `.polygon`); instance encoding, layer grouping, 16x16 chunk grid, patching in `MetalPCBRenderer.init` | `BoardCanvasView` (`CAMetalLayer` + `CAMetalDisplayLink`) |
| Schematic sheet canvas | Metal, same renderer | `PCBScene` with `SceneLayer.schematic` | same; schematic objects paint "direct" in source order, Normal/Darken blend | same view (`DocumentCanvas`) |
| Library symbol / footprint canvas | Metal, same renderer | `PCBScene` from `LibraryScene` | same | same view |
| Overlays (selection, edit preview, guides, grid, net highlight, net labels, DRC markers) | Metal, one extra `MetalPCBRenderer` per overlay | small `PCBScene` built by the canvas | same code path as a board | encoded into the board's command buffer |
| PCB 3D | Metal | `PCB3DScene` (stack rows, barrels, envelopes, STEP instances) | Stack built in Derived (`PCB3DStack.swift`); STEP meshes from OCCT; instancing groups in `MetalPCB3DRenderer.place` | `MTKView` (paused, explicit `draw()`) |
| Thumbnails, pick chooser, Properties preview, Net Probe tiles, Outputs previews, dimension diagram | CoreGraphics (CPU) | `PCBScene` cut to the tile | none: CG paths per object, one bitmap mask per layer group | returns `CGImage` |
| iOS Simulator canvas | CoreGraphics fallback | `PCBScene` | as above | `CALayer.contents` |
| Schematic PDF (OutJob, print) | CG PDF context, text with `CTLineDraw` | `SchematicOutputPage` | none | `Data` |
| 2D vector export PDF / SVG | CG PDF context / own `SVGWriter` | `PCBScene` -> `PaintStep` list | none | `Data` |
| 3D vector export (hybrid) | same sinks | flat 2D scene + projected body triangles | face merge and depth sort in `CoreGraphicsPCB3DRenderer` (plain Swift) | `Data` |
| PNG (CLI, tests) | Metal offscreen + readback, or CG; ImageIO encodes | `PCBScene` | as the canvas | `Data` |

Verified:
- One canvas view serves sheets, boards and libraries: `DocumentCanvas` mounts `MetalBoardCanvas` (`Swiftium/Workspace/EditorShell.swift:1941`, `:1943`); sheet `:1291`, PCB `:1308`, library `Swiftium/Library/LibraryEditor.swift:36`. SwiftUI `Canvas` is used only for small widgets (`InspectorKit.swift:123`, `PropertyDimensionDiagram.swift:52`, `NetProbeView.swift:176`, ...).
- The scene model is one enum of six geometries: track, arc, pad, polygon (contours + mesh), image, text (`Derived/PCB/PCBScene.swift:58-65`), one object struct (`:88-106`).
- No `.metal` files. Both shaders are Swift string literals compiled at run time (`Render/MetalPCBRenderer.swift:394`, `:1348-1436`; `Render/MetalPCB3DRenderer.swift:147`, `:406-450`).
- Every overlay is a full renderer: `Swiftium/PCB/MetalBoardCanvas.swift:515`, `:547`, `:668`; seven are drawn per frame (`selectionRenderers`, `:576-579`) plus the net overlay.
- CPU raster callers: `Render/NetProbeRenderer.swift:27`, `:96`; installed by `Swiftium/PCB/PcbViewer+Thumbnails.swift:7`, `BoardViewModel+ProbeTiles.swift:13`, `Project/OutputsModel+Renderers.swift:9-12`, `Library/PropertyDimensionDiagram.swift:47`; simulator fallback `MetalBoardCanvas.swift:443-469`.

### 1.2 Line counts (SwiftiumRender, 3,212 lines)

Estimated from line ranges per file; the last column is a grep count of lines naming a Metal symbol.

| File | Lines | Neutral logic | Metal-touching | CG / CoreText | Names Metal |
|---|---:|---:|---:|---:|---:|
| `MetalPCBRenderer.swift` | 1,437 | ~980 | ~325 + 87 MSL | ~45 | 117 |
| `MetalPCB3DRenderer.swift` | 464 | ~230 | ~190 + 43 MSL | 4 | 51 |
| `MetalGlyphAtlas.swift` | 91 | ~45 (keyed by `CTFont`) | ~15 | ~30 | 6 |
| `MetalPaintingPlan.swift` | 95 | 95 | 0 | 0 | 0 |
| `RenderSupport.swift` | 235 | ~150 | 0 | ~85 | 1 |
| `CoreGraphicsPCBRenderer.swift` | 327 | ~70 | 0 | ~255 | 0 |
| `CoreGraphicsPCB3DRenderer.swift` | 268 | ~240 | 0 | ~28 | 0 |
| `PCBVectorExport.swift` | 133 | ~50 | 0 | ~80 | 0 |
| `NetProbeRenderer.swift` | 109 | ~85 | 0 | ~24 | 0 |
| `PCBRendering.swift` | 53 | ~40 | ~13 | 0 | 5 |
| **Total** | **3,212** | **~2,000** | **~545 + 130 MSL** | **~550** | 180 |

App and Editor: `Swiftium/PCB/MetalBoardCanvas.swift` 1,171 (156 Mac-only and 109 iOS-only lines in `#if` blocks, ~50 in platform extensions, ~850 neutral orchestration inside the view subclass); `Board3DCanvas.swift` 377; `Board3DBuild.swift` 33; UI-free: `CanvasCamera` 90, `CanvasInput` 21, `CanvasOverlayPublication` 70, `Editor/Canvas/*` 496.

## 2. Metal surface and the two seams

### 2.1 Inventory (verified)

2D (`Render/MetalPCBRenderer.swift`):
- Device/queue: system default device; queue, library and pipelines cached per device in a process-wide `Mutex` (`:377-378`, `:392-397`).
- Pipelines: 15 states from 4 vertex and 14 fragment functions (`:413-427`). Two attachment kinds: `r8Unorm` mask with MAX blending, or `bgra8Unorm` source-over (`:405-408`).
- Shaders: 87 lines of MSL. Analytic coverage in the fragment shader (capsule, ring sector, one pad formula with drill cut, `:1377-1393`): smooth edges without multisampling. Positions are high/low float pairs (`split`, `:140-143`; `pixel()`, `:1354`). No compute.
- Instancing without vertex descriptors: shaders index the buffer by `vertex_id` / `instance_id` (`:1367`); a sub-range draw binds the buffer at a byte offset (`:1188-1189`). One 96-byte instance layout for shapes, glyph quads and images (`:10-17`, `:428`).
- Buffers: `storageModeShared`, filled once, never rewritten (a patch allocates new ones, `:230-241`). Small uniforms via `setVertexBytes` / `setFragmentBytes`.
- Textures: `bgra8Unorm` target (`:1064-1070`); one private `r8Unorm` mask per device and size (`:1119-1130`); glyph atlas `r8Unorm` 2D array, 2048 x 2048 pages, 5 mips made by a blit (`Render/MetalGlyphAtlas.swift:18`, `:67-90`); images `rgba8Unorm` (`:616-622`); CPU-rastered coverage `rgba8Unorm` (`:1042-1046`).
- Layer compositing: per layer group, clear the mask in a scissor, draw the group into it with MAX blend, then a full-screen triangle composites the mask in the layer colour and opacity (`:1287-1303`). No per-layer colour targets, no depth, no stencil, single sample (`:1082`).
- Darken (schematic): five fragment functions read the destination colour (`[[color(0)]]`, `:1395-1405`, `:1417`, `:1426`, `:1435`). Apple-GPU feature; the Simulator cannot compile it, hence the CG fallback (`MetalBoardCanvas.swift:222`).
- Presentation: `CAMetalLayer` (`:336`) + `CAMetalDisplayLink`, 30 to 120 Hz, paused when idle, max 3 frames in flight (`MetalBoardCanvas.swift:414-416`, `:741`, `:771`); GPU time from the command buffer (`:751-752`).

3D (`Render/MetalPCB3DRenderer.swift`): 4 pipelines from 2 + 2 functions (`:168-171`), 43 lines of MSL, `depth32Float` reversed-Z, two depth states (`:109`, `:172-177`), depth bias (`:356`), indexed instanced draws (`:319`, `:328`), flat shading from derivatives (`:434`), 4x MSAA chosen by the `MTKView` (`Board3DCanvas.swift:170`).

Public APIs take Metal types: `draw(to: MTLTexture, ..., drawable: CAMetalDrawable?) -> (MTLCommandBuffer, Double)` (`MetalPCBRenderer.swift:1074-1076`), `device` (`:277`), `makeTarget` (`:1064`); 3D `encode(_ encoder: MTLRenderCommandEncoder, ...)` (`:292`), `render(_ pass:, drawable:)` (`:368`).

Inference: everything exists in D3D11 feature level 11_0 except framebuffer fetch.

### 2.2 Seam A: "GPU device" protocol

Realistic in size (about 25 calls; one shared renderer, two thin backends of 300 to 500 lines, shaders twice). Problems: (1) Darken cannot be expressed; the protocol needs a semantic escape anyway. (2) Metal idioms (buffer offset as instance base, per-draw `setVertexBytes`, encoders as passes, immutable shared buffers) have no direct D3D11 twin. (3) Every Metal call in the working renderer gets wrapped; the review surface is all ~545 Metal-touching lines. (4) The plan still exists only as GPU calls and cannot be tested without a GPU.

### 2.3 Seam B (recommended): scene plan + frame plan, native executor

- Scene plan (retained, neutral): today's `MetalLayerGeometry` (`:23-71`), its build (`:586-710`), `patch` (`:186-270`), `patchedGroups` (`:786-895`), staged open, chunking. It needs only a CPU-writable buffer and an opaque texture handle from the backend.
- Frame plan (per frame, neutral): what `encode` decides (`:1114-1321`): paint order, realistic composition, culling, scissors, mask-then-composite, direct runs, vector text versus atlas, dim, overlays; emitted as passes with about ten draw kinds (shapes, mesh, glyphs, image, coverage, composite, fill; modes mask / direct / darken).
- Backend (native): buffers, textures, shaders, pipelines, execute a frame plan, present, read back. Metal backend = today's encoder calls and shader string, moved.

| Criterion | A | B |
|---|---|---|
| Shared abstraction | ~25 GPU calls with identical meaning on both APIs | ~10 draw kinds + buffer/texture handles |
| Darken | escape hatch | a draw mode (Metal fetches; D3D copies the target region and samples it) |
| Apple renderer edits | wrap every Metal call | move decisions into plan emission; Metal calls unchanged in the executor |
| Shaders | 130 lines MSL + HLSL | same |
| Testability | needs a GPU | plan is a value, comparable on any OS |
| Performance | call per GPU call | one array of a few hundred items per frame |

Rejected: one native renderer per platform consuming `PCBScene` (duplicates ~980 lines of grouping and patch logic; they would drift). Rejected: a third-party portable GPU layer (new dependency, replaces Metal on Apple).

Inference: make plan types generic over the backend so Apple specialises to direct `MTLBuffer` use; in HLSL mark the high/low sum `precise`; D3D11 does not add the start instance to `SV_InstanceID`, pass the base in a constant; D3D11 is enough (D3D12 buys nothing at a few hundred draws per frame).

## 3. CoreGraphics

### 3.1 Dependencies (verified)

| Use | Where | Types |
|---|---|---|
| Schematic PDF | `Render/CoreGraphicsPCBRenderer.swift:8-34` | CG PDF context |
| Text as real text | `:316-323` | `CTLineDraw` |
| Blend modes | `:222` Darken, `:231` Luminosity | `CGBlendMode` |
| CPU raster of a layer group | `:148-167` | bitmap as clip mask, colour fill |
| 2D vector PDF | `:51-92`, `Render/PCBVectorExport.swift:56-68` | PDF context, transparency layers (`:84-88`) |
| SVG | `PCBVectorExport.swift:11-52`, `:70-109` | own writer fed `CGPath` (`:33`), `CGPath.subtracting` (`:89`) |
| SVG text outlines | `:114-133` | `CTRun`, `CTFontCreatePathForGlyph`, `CGPath.intersection` |
| Object outlines | `sceneOutline`, `CoreGraphicsPCBRenderer.swift:246-271` | `CGMutablePath`; pad path from `Derived/Scene/Picking.swift:59` |
| PNG | `Render/RenderSupport.swift:143-151` | ImageIO |
| Coverage fallback for the GPU | `RenderSupport.swift:183-212` | CG even-odd fill into a bitmap |
| Glyph atlas raster | `Render/MetalGlyphAtlas.swift:77-85` | gray `CGContext`, `CTFontDrawGlyphs` |
| Return types | `CoreGraphicsPCBRenderer.image`, `NetProbeRenderer.image/thumbnail`, `MetalPCB3DRenderer.image` | `CGImage` (also held in Editor state) |

### 3.2 Own vector abstraction?

Half. `PaintStep` and `paintSteps` (`CoreGraphicsPCBRenderer.swift:107-132`) are a neutral description of a PCB page, consumed by the CG raster, the PDF page and the SVG page. `SVGWriter` is own. There is no own PDF writer, and the geometry between `PaintStep` and the sinks is `CGPath`. PDF is not portable today; SVG nearly is.

### 3.3 Recommendation

1. A vector sink protocol (page, fill even-odd, stroke round, group alpha, blend mode, image, text) and a plain path value replacing `CGPath` in `sceneOutline`, `boardPath`, `textOutline`, `SVGWriter.pathData`. Sinks: CG context (Apple, same calls as today), SVG (exists), own PDF (Windows).
2. Own PDF scope (inference): paths, alpha, blend modes, transparency groups, images; text as glyph outlines plus an invisible standard-font run for search. No byte-equality with the Mac.
3. Do not port the CPU raster renderer: on Windows, thumbnails, tiles, previews and PNG go through the GPU plan offscreen (`png`, `MetalPCBRenderer.swift:1333`; `draw` already has `dim`, `overlay`, `overlayMinimumLineWidth`, `:1074-1076`, the composition of `NetProbeRenderer.swift:77-86`).
4. Windows-only helpers: a PNG encoder (own on the zlib target, or WIC) and an even-odd coverage rasteriser.

## 4. Text

Verified:
- PCB stroke text is own: `Derived/Scene/StrokeFont.swift` (136 lines, no CoreText); the builder emits round-pen tracks (`docs/ai-reference/features/pcb-viewing.md:50`).
- Everything else is CoreText inside Derived, `Derived/Scene/SceneTextLayout.swift` (541 lines): font by name, default Helvetica (`:112-114`), traits (`:118`); embedded fonts from bytes (`:49`, `:113`), OS/2 cell (`:55-63`); `CTLine` layout with kerning switch (`:128-135`), justification (`:138-144`), ink bounds (`:287`); outlines per glyph (`:379`) flattened by `CGPath.flattened` (`:396`), triangulated (`:453`), used for knockouts (`:332`), picking (`:516`), Gerber, 3D. Also `SchematicTextFrame.swift:31-39` (`CTTypesetter`), `SchematicOverbar.swift:28-40`, `PCBNetLabels.swift:41`.
- Render: atlas keyed by `CTFont` + `CGGlyph`, rastered at 64 px (`MetalGlyphAtlas.swift:19`, `:82`); text taller than 48 px on screen uses the Derived outline mesh (`MetalPCBRenderer.swift:315`, `:934-958`).

No TrueType scene can be built on Windows without a text service in Derived (wiki stage 3 K3, `Package-migration.md:432`).

The Windows shim must supply: resolve a face (name + traits, or embedded bytes, installed check); metrics (units per em, ascent, descent, cap height, underline, bbox, OS/2 win ascent/descent); shape a line (glyph ids, positions, kerning on/off, width, offset for a string index); line break for a width; glyph outline contours and ink bounds; glyph coverage for the atlas; family list. DirectWrite covers all (inference).

Byte-identical Apple output: only by keeping CoreText on Apple behind the service (code moved, not rewritten). An own TrueType reader on both platforms changes Apple output (flattening, kerning source, fallback) and needs a CFF interpreter (`SceneTextLayout.swift:121`). Windows TrueType geometry will differ slightly from the Mac's; "viewer = export" still holds per platform. Altium lays out with the Windows text stack (the code imitates GDI rules, `:291`), so Windows may land closer to native (inference).

## 5. Canvas host and input

Verified:
- `MetalBoardCanvas` is `NSViewRepresentable` / `UIViewRepresentable` (`MetalBoardCanvas.swift:118`, `:131`); the view `BoardCanvasView` owns the `CAMetalLayer`, is the display-link delegate and holds most canvas logic (`:158`).
- UI-free already: `CanvasCamera`, `CanvasInput`, `CanvasOverlayPublication<Prepared>` (generic over the renderer, `:9`), and `CanvasControls` as the whole contract with viewers (callbacks in world points, `Editor/Canvas/CanvasControls.swift:77-143`).
- Platform events are reduced to a neutral pointer path in the view: `pointerDown/Dragged/Up`, `hover`, `scroll`, `zoom` (`:852-916`). Mac adapters `:919-1026` (mouse, right-drag pan, chord zoom, wheel with Cmd/Ctrl zoom, magnify, keys, Option flags monitor, cursor). iOS adapters `:1028-1115`, `:1140-1170` (pan, pinch, taps, long-press rectangle, hover, hardware keys, context menu). Pencil is a plain touch.
- Neutral but inside the view (~850 lines): renderer build lifecycle and staged open (`:31-68`, `:341-424`), overlay building (`:527-574`), net labels (`:618-681`), net overlay (`:510-524`), pointer state machine and rectangle state (`:243-275`, `:879-907`).
- Platform-only: rubber band as `CAShapeLayer` (`:246`), pick chooser popover (`:815-840`), menus, cursor image, accessibility value (`:785-793`).
- 3D: SwiftUI gestures (`Board3DCanvas.swift:63-76`), camera maths in Derived, `MTKView` + `Board3DRendererHost` (`:190-308`).

WinUI `SwapChainPanel` host:
- Reuse unchanged: `CanvasControls`, `CanvasCamera`, `CanvasInput`, `CanvasOverlayPublication`, `SelectionOverlay`, `ViolationMarker`, key router, the three viewers, `PCB3DViewState`, `Board3DBuild`.
- Reuse after extraction (R3): the ~850 neutral lines as a UI-free canvas core.
- Re-implement: panel + swap chain + resize + DPI scale + device lost; on-demand frame scheduling; pointer adapter (mouse, wheel, touchpad, pen, touch gestures); keyboard adapter and focus; edit command routing; cursor, context menu, pick chooser flyout, accessibility peer; the 3D pane.

## 6. Interactive editing

Today (verified):
- Overlays are encoded in the same frame as the board: board, optional dim, net overlay, then each selection renderer (`MetalPCBRenderer.swift:1088-1107`). Nothing lags a pan.
- Each overlay is a separate renderer over a small scene, including DRC violation markers in the guides overlay (`MetalBoardCanvas.swift:544-579`). Decorations, guides and grid rebuild on every zoom change (`:539-540`, `:556-571`; `Editor/Canvas/ViolationMarker.swift:17`).
- Drag preview = `CanvasControls.editOverlay`. Sheet: built off the main actor, latest wins (`SheetViewer.swift:1021-1040`). Library: synchronous (`LibraryViewer.swift:1018`). PCB viewer: no drag editing (no `onEditBegin`; only `SheetViewer.swift:265`, `LibraryViewer.swift:288`).
- Dragged objects are hidden by filtering the scene (`SheetViewer.swift:613-617`, `LibraryViewer.swift:343-349`), which bumps the revision and builds a renderer. The code names the missing piece: "a renderer-side identity mask if PcbDoc moves need it" (`LibraryViewer.swift:340-342`).

GPU buffers after a scene patch (verified): unchanged groups reuse buffers (`patchedGroups`, `:786-895`). A changed group is patched into new buffers: whole instance and mesh buffers copied, changed slots rewritten, removed objects collapsed, added ones in a trailing cell (`:186-270`, `:171`); rebuilt after 64 patches or a quarter changed (`:187-188`). Neither full re-upload nor sub-range update: cost follows the edited layer group. Full renderer build when a text or image is added, removed or changed other than moved (`:489-496`, `:566`). Measured in docs (Debug, TI board, ~379k slots): renderer patch ~58 ms, update 89 to 119 ms (`pcb-editing.md:561`, `:610`).

Dynamic overlay for 60 Hz: not as such. Each overlay change builds a scene and a renderer: 15 pipeline lookups by string key under a mutex (`:399-401`), drill-hole scan, grouping, new buffers, and for text a new atlas texture (`:772-773`). No frame times for the large board are recorded (`tools/perf-baseline.json:540-557`, `ms: null`).

Additions to the contract (plan-level, one design for both backends):
1. Dynamic overlay batch: long-lived, reusable growable buffers; `set(objects)` re-encodes instances only (`encodePlain`, `:147`). Backends add a "dynamic buffer" kind.
2. Shared glyph atlas per device or canvas, growing incrementally.
3. Screen-space sized instances (the shader already has a pixel minimum width, `:1357`): handles, dashes, markers, grid, rubber band never rebuild on zoom; the rubber band leaves `CAShapeLayer`.
4. Hide mask `Set<SceneIdentity>` using existing `slots` (`:52-55`) and the collapsed quad, instead of filtering the scene; removes the Esc flash of `perf-review-2026-11.md:46-50`.
5. Incremental add/delete exists (the patch). Later: TrueType text patchable (with item 2); sub-range writes as a backend optimisation.

Rule for the editor (matches `AGENTS.md:103`): during a gesture only the overlay batch and the hide mask change; scene patch and renderer patch run once, at commit.

## 7. Verdict

### 7.1 Layering

```
Model snapshot
   v
Derived (neutral): PCBScene / PCB3DScene        <- TextService (CoreText on Apple | DirectWrite on Windows)
   v
Render core (neutral Swift, new):
   ScenePlan    retained groups, buffers, chunks, slots; build / staged open / patch   (today: MetalPCBRenderer.init, patch, patchedGroups)
   OverlayBatch dynamic instances, hide mask                                           (new)
   FramePlan    passes -> draws, culling, order, dim                                   (today: MetalPCBRenderer.encode)
   VectorPlan   PaintStep list -> VectorSink                                           (today: paintSteps + CGPath)
   v
Backend (native, small):
   Metal (Apple): buffers, textures, 15+4 pipelines, MSL, execute, present             <- today's code, moved
   D3D11 (Windows): same contract, HLSL, darken by target copy                         <- new
   Vector sinks: CGContext (Apple) | SVG (own) | PDF (own, Windows)
   v
Host:
   Canvas core (UI-free, Editor target, generic over the renderer)                     <- extracted from BoardCanvasView
   Apple: NSView/UIView + CAMetalLayer + CAMetalDisplayLink; MTKView for 3D
   Windows: SwapChainPanel + swap chain + pointer/keyboard adapters
```

### 7.2 Required changes (S = one file / under ~150 lines, M = one module, L = crosses modules)

| # | What | Why | Where | Blast | Kind |
|---|---|---|---|---|---|
| R1 | Split `MetalPCBRenderer` into neutral `ScenePlan` + `FramePlan` and a Metal executor; keep its init and `draw` as a facade | the seam for both goals; plan testable without a GPU | `Render/MetalPCBRenderer.swift`, `MetalPaintingPlan.swift`, `RenderSupport.swift` | M-L | internal, behaviour-identical; guarded by `MetalPCBRendererTests` (digests, pixels), `RealisticRenderingTests`, `SingleLayerModeTests` |
| R2 | Neutral renderer API: frame value, opaque target, frame ticket instead of Metal types | host must not need Metal types | Render public API, `MetalBoardCanvas.swift`, `Board3DCanvas.swift` | M | additive protocol |
| R3 | Extract ~850 neutral lines of `BoardCanvasView` into a UI-free core generic over the renderer | Windows host reuse | `Swiftium/PCB/MetalBoardCanvas.swift` -> `EditorPCB/PCB/` | M | move + adapters; guarded by `CanvasLifecycleTests` |
| R4 | Overlay batch + shared atlas + screen-space instances | 60 Hz previews, live DRC, no rebuild on zoom | Render core, shader flag, canvas core | M | contract addition |
| R5 | Hide mask by identity | no rebuild at drag start/cancel | Render core; `SheetViewer.shownScene`, `LibraryViewer.shownScene` | S-M | contract addition |
| R6 | Text service in Derived | TrueType scenes on Windows | `SceneTextLayout.swift`, `SchematicTextFrame.swift`, `SchematicOverbar.swift`, `PCBNetLabels.swift`, `MetalGlyphAtlas.swift`, CG text draws, Session font list | L | contract change in Derived; Apple identical if moved |
| R7 | Vector sink + path value; own PDF sink | PDF/SVG without CG | `CoreGraphicsPCBRenderer.swift`, `PCBVectorExport.swift`, `CoreGraphicsPCB3DRenderer.swift`, `Picking.swift:59` | M | additive |
| R8 | 3D split; replace Apple `simd` matrix/quaternion types in Derived API | 3D on Windows; `simd` module is Apple-only | `MetalPCB3DRenderer.swift`, `Derived/PCB/PCB3DModel.swift:37`, `SwiftiumSTEP/STEPModelLoader.swift` | M | refactor + type change |
| R9 | Opaque raster image instead of `CGImage` | thumbnails/tiles/previews on Windows | `NetProbeRenderer.swift`, `Editor/Canvas/PickChoice.swift`, `PcbViewer.swift` previews, outputs | M | contract change |
| R10 | D3D11 backend, HLSL (~130 lines), darken by copy, PNG encoder, coverage rasteriser, host and input adapters | the port | new files | L | additive |

Order: R1, R2 first on Apple; R4, R5 before PCB drag editing is written; R3 before the Windows host; R6 before Windows scene work; R7 to R10 with the port.

### 7.3 Right as it is

- One semantic scene type feeds every surface and overlay; the renderer never sees a document (`architecture.md:70`).
- Render depends only on Model and Derived; Editor targets never import Render or Metal; the canvas talks to viewers only through `CanvasControls` in world coordinates.
- Small portable GPU design: one instance layout, analytic shapes without MSAA, mask with MAX blend, no compute, 130 shader lines.
- Retained geometry with chunk culling, per-object slots, lineage patch and staged open: keep the logic, change only its storage type.
- Overlays in the board's frame; stroke font, triangulation, SVG writer and 3D vector maths are own code; camera/key/slop rules are UI-free and tested.

### 7.4 Top risks

1. Text on Windows: DirectWrite versus CoreText changes TrueType geometry in Gerber/PDF; owner decision and a reference run needed.
2. R1 touches the working Apple renderer; mitigate with a pure move and the existing digest/pixel tests.
3. Darken needs a target copy on D3D; code only Windows exercises.
4. Building the PCB editor before R4/R5 locks in the per-overlay-renderer pattern.
5. 60 Hz at 10^6 primitives is unmeasured; fill rate of mask + composite and Windows integrated GPUs are unknown.
6. Memory on Windows: 96 bytes per instance, upload path and possible CPU copy.
7. Float precision of the high/low split in HLSL.
8. PDF on Windows is a new writer.
9. `simd`, `CGPath` and `CGImage` in Derived/Editor public APIs block Windows compilation before any rendering.

### 7.5 Not verified

Nothing compiled or run; no Windows statement tested. Category line counts are estimates. Not read in full: test files, `PCB3DStack.swift`, `PCBSceneBuilder.swift`, `SpatialIndex.swift`, the two perf-review docs (searched only).
